import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// The composer's footer row (`DeckFittingRow`): the form it shows at each width is the one
/// `ViewThatFits` picks, and what changes around it does not build its forms again.
@MainActor
final class DeckFittingRowTests: XCTestCase {
    private enum Form: CaseIterable { case words, symbols, least }

    @Observable
    final class Model {
        var name = "Claude Opus"
        var around = 0
    }

    /// What was built and shown, kept outside the views.
    private final class Log {
        var builds: [Form: Int] = [:]
        var shown: Form?
        var total: Int { builds.values.reduce(0, +) }
    }

    private struct Controls: View {
        let form: Form
        let model: Model
        let log: Log

        var body: some View {
            let _ = log.builds[form, default: 0] += 1
            HStack(spacing: 4) {
                if form != .least { Text(form == .words ? "5h 18% · 7d 14%" : "●").fixedSize() }
                Text(model.name).lineLimit(1)
                if form == .words { Text("Bypass").fixedSize() }
            }
            .frame(height: 28)
        }
    }

    private struct Fitting: View {
        let model: Model
        let log: Log

        var body: some View {
            HStack(spacing: 0) {
                Text("\(model.around)").frame(width: 40)
                DeckFittingRow(forms: Form.allCases, height: 28) { form, shown in
                    Controls(form: form, model: model, log: log)
                        .onAppear { if shown { log.shown = form } }
                        .deckHelp("tip \(form)")
                }
            }
        }
    }

    private struct System: View {
        let model: Model
        let log: Log

        var body: some View {
            HStack(spacing: 0) {
                Text("\(model.around)").frame(width: 40)
                ViewThatFits(in: .horizontal) {
                    ForEach(Form.allCases, id: \.self) { form in
                        Controls(form: form, model: model, log: log).onAppear { log.shown = form }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }

    private func host(_ view: some View, width: CGFloat) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: -30_000, y: -30_000, width: width, height: 60),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view.frame(maxWidth: .infinity, maxHeight: .infinity))
        window.orderFrontRegardless()
        window.setContentSize(NSSize(width: width, height: 60))
        spin(window)
        return window
    }

    private func spin(_ window: NSWindow, _ seconds: TimeInterval = 0.1) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            window.contentView?.layoutSubtreeIfNeeded()
        }
    }

    func testItShowsWhatViewThatFitsPicksAtEveryWidth() {
        let model = Model(), ours = Log(), system = Log()
        let a = host(Fitting(model: model, log: ours), width: 500), b = host(System(model: model, log: system), width: 500)
        defer { a.orderOut(nil); b.orderOut(nil) }
        var seen = Set<Form>()
        for width in Array(stride(from: CGFloat(500), through: 90, by: -10)) + Array(stride(from: CGFloat(95), through: 500, by: 15)) {
            for window in [a, b] { window.setContentSize(NSSize(width: width, height: 60)); spin(window, 0.04) }
            XCTAssertEqual(ours.shown, system.shown, "at \(width)")
            if let shown = ours.shown { seen.insert(shown) }
        }
        XCTAssertEqual(seen, Set(Form.allCases), "every form had its turn")
    }

    /// The model's name changes with the width as it is: the row follows both ways.
    func testItFollowsWhatItShows() {
        let model = Model(), log = Log()
        let window = host(Fitting(model: model, log: log), width: 340)
        defer { window.orderOut(nil) }
        XCTAssertEqual(log.shown, .words)
        model.name = "Gemini 4 Neon 1M Extra High"
        spin(window)
        XCTAssertEqual(log.shown, .symbols)
        model.name = String(repeating: "A long name ", count: 6)
        spin(window)
        XCTAssertEqual(log.shown, .least)
        model.name = "Opus"
        spin(window)
        XCTAssertEqual(log.shown, .words, "back to its words once they fit again")
    }

    /// What made typing lag: `ViewThatFits` builds all its forms again for each change beside it.
    func testAChangeAroundItBuildsNothingInIt() {
        for (width, form) in [(CGFloat(500), Form.words), (100, .least)] {
            let model = Model(), log = Log()
            let window = host(Fitting(model: model, log: log), width: width)
            defer { window.orderOut(nil) }
            XCTAssertEqual(log.shown, form)
            if form == .words {
                XCTAssertEqual(Set(log.builds.keys), [.words], "the narrower forms are not built where the words fit")
            }
            let before = log.total
            for _ in 0..<10 { model.around += 1; spin(window, 0.02) }
            XCTAssertEqual(log.total, before, "at \(width)")
            // A change of its own builds each form there is once, not once for each time it is measured.
            let forms = log.builds.count
            for i in 0..<10 { model.name = "Opus \(i)"; spin(window, 0.02) }
            XCTAssertLessThanOrEqual(log.total - before, 10 * forms + forms, "at \(width)")
        }
    }

    /// The forms kept out of sight take no pointer and show no tip.
    func testTheFormsMeasuredOutOfSightAreHidden() throws {
        let window = host(Fitting(model: Model(), log: Log()), width: 100)
        defer { window.orderOut(nil) }
        var tips: [NSView] = []
        func walk(_ view: NSView) {
            if !view.trackingAreas.isEmpty, !(view is NSHostingView<AnyView>), view !== window.contentView { tips.append(view) }
            view.subviews.forEach(walk)
        }
        walk(try XCTUnwrap(window.contentView))
        XCTAssertEqual(tips.filter { !$0.isHiddenOrHasHiddenAncestor }.count, 1, "\(tips)")
    }

    func testTheRoomiestThatFitsIsShown() {
        let widths: [Form: CGFloat] = [.words: 400, .symbols: 200]
        func shown(_ available: CGFloat?, _ widths: [Form: CGFloat]) -> Form {
            Form.allCases[DeckFittingRow<Form, EmptyView>.fitting(Form.allCases, widths: widths, in: available)]
        }
        XCTAssertEqual(shown(400, widths), .words)
        XCTAssertEqual(shown(399, widths), .symbols)
        XCTAssertEqual(shown(199, widths), .least)
        XCTAssertEqual(shown(nil, widths), .words, "before it is laid out")
        XCTAssertEqual(shown(300, [.words: 400]), .symbols, "not measured yet: shown, so it is measured")
    }
}
