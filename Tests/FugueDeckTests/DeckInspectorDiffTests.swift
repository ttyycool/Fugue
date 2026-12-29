import AppKit
import SwiftUI
import XCTest
@testable import FugueDeck

/// The inspector's Changes tab with a large working-tree diff.
@MainActor
final class DeckInspectorDiffTests: XCTestCase {
    /// A diff of `files` files, each with hunks of `linesPerHunk` lines: context, removals and
    /// additions, some long, some CJK.
    static func syntheticDiff(files: Int, hunksPerFile: Int, linesPerHunk: Int) -> (diff: String, files: [DeckGitFileChange]) {
        var out = ""
        var changes: [DeckGitFileChange] = []
        for f in 0..<files {
            let path = "Sources/Module\(f)/File\(f).swift"
            changes.append(DeckGitFileChange(status: "M", path: path))
            out += "diff --git a/\(path) b/\(path)\nindex 1111111..2222222 100644\n--- a/\(path)\n+++ b/\(path)\n"
            for h in 0..<hunksPerFile {
                let start = 10 + h * 400
                var body: [String] = []
                var old = 0, new = 0
                for i in 0..<linesPerHunk {
                    switch i % 5 {
                    case 0, 1:
                        body.append(" let context\(i) = value(\(i)) // 上下文 \(i)"); old += 1; new += 1
                    case 2:
                        body.append("-let removed\(i) = legacy(\(i))"); old += 1
                    case 3:
                        body.append("+let added\(i) = modern(\(i), " + String(repeating: "argument, ", count: 12) + "last)"); new += 1
                    default:
                        body.append("+// 新增的注释 \(i)：说明这一行为什么改动"); new += 1
                    }
                }
                out += "@@ -\(start),\(old) +\(start),\(new) @@ func section\(h)()\n" + body.joined(separator: "\n") + "\n"
            }
        }
        return (out, changes)
    }

    private func hostInspector(_ store: DeckStore, size: NSSize = NSSize(width: 520, height: 860)) -> (NSHostingView<some View>, NSWindow) {
        let hosting = NSHostingView(rootView: DeckInspectorView(store: store, palette: .light).frame(width: size.width, height: size.height))
        hosting.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30_000, y: -30_000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = hosting
        window.orderFrontRegardless()
        return (hosting, window)
    }

    private func settle(_ hosting: NSView, seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            hosting.layoutSubtreeIfNeeded()
            hosting.displayIfNeeded()
        }
    }

    /// The Changes list, the tallest of the scroll views (each file's lines are in one of their own).
    private func changesList(in hosting: NSView) throws -> NSScrollView {
        try XCTUnwrap(scrollViews(in: hosting).max { ($0.documentView?.bounds.height ?? 0) < ($1.documentView?.bounds.height ?? 0) })
    }

    private func scrollViews(in view: NSView) -> [NSScrollView] {
        ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrollViews(in:))
    }

    private func height(_ list: NSScrollView) -> CGFloat { list.documentView?.bounds.height ?? 0 }

    /// What each file with a line wider than its card takes for a scroll bar that is always there (a
    /// Mac with a mouse; the test process learns of it in its first moments).
    private var scrollBarHeight: CGFloat {
        NSScroller.preferredScrollerStyle == .legacy ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
    }

    /// Scrolls to a fraction of the way.
    private func scroll(_ list: NSScrollView, to fraction: CGFloat, in hosting: NSView) {
        list.contentView.scroll(to: NSPoint(x: 0, y: max(0, (height(list) - list.contentView.bounds.height) * fraction)))
        list.reflectScrolledClipView(list.contentView)
        settle(hosting, seconds: 0.4)
    }

    private var shots = 0

    /// Dark pixels where the list is: 0 when nothing is built there. `FUGUE_DECK_SNAPSHOT_DIR` keeps
    /// the picture.
    private func ink(of list: NSScrollView, in hosting: NSView) throws -> Int {
        hosting.displayIfNeeded()
        let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        if let dir = ProcessInfo.processInfo.environment["FUGUE_DECK_SNAPSHOT_DIR"] {
            shots += 1
            try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("inspector-diff-\(shots).png"))
        }
        // From the top, as the picture's rows go.
        let frame = list.convert(list.bounds, to: hosting)
        let top = hosting.isFlipped ? frame.minY : hosting.bounds.height - frame.maxY
        let scale = CGFloat(rep.pixelsWide) / hosting.bounds.width
        var dark = 0
        for y in stride(from: Int(top * scale) + 4, to: Int((top + frame.height) * scale) - 4, by: 2) {
            for x in stride(from: 0, to: rep.pixelsWide, by: 2) {
                if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                   c.redComponent + c.greenComponent + c.blueComponent < 1.2 { dark += 1 }
            }
        }
        return dark
    }

    /// One of everything the list shows: long and short hunks, line numbers of four digits, long and
    /// wide lines, tabs, a binary, a deleted and untracked files.
    private static func everyKindOfChange() -> DeckGitStatus {
        var (diff, files) = syntheticDiff(files: 3, hunksPerFile: 4, linesPerHunk: 15)
        diff += "diff --git a/logo.png b/logo.png\nindex 1..2 100644\nBinary files a/logo.png and b/logo.png differ\n"
        diff += "diff --git a/Gone.swift b/Gone.swift\ndeleted file mode 100644\nindex 1..0\n--- a/Gone.swift\n+++ /dev/null\n@@ -1,2 +0,0 @@\n-a\n-b\n\\ No newline at end of file\n"
        diff += "diff --git a/Long.swift b/Long.swift\nindex 1..2 100644\n--- a/Long.swift\n+++ b/Long.swift\n@@ -98760,250 +98760,250 @@ func long()\n"
        diff += (0..<50).flatMap { i in [
            " \t\tif value\(i) { return }",
            "-        XCTAssertNil(claude.launchParams(target: .newSession, cwd: nil, label: nil, sessionLabel: \(i)))",
            "+// 说明 \(i)：this line 混排 English words 以及中文，还有 emoji 🎉✅，长到需要折行才能放得下，一行放不下的",
            "+" + String(repeating: "x", count: 20 + i * 7),
            " ",
        ] }.joined(separator: "\n") + "\n"
        files += [.init(status: "M", path: "logo.png"), .init(status: "D", path: "Gone.swift"), .init(status: "M", path: "Long.swift"),
                  .init(status: "??", path: "New.swift"), .init(status: "T", path: "link")]
        return DeckGitStatus(is_repo: true, branch: "main", files: files, diff: diff)
    }

    /// The main thread's time to show a ~1000-line diff when the git status lands (as it does a
    /// second or two after Deck starts). `FUGUE_DECK_DIFF_FILE=<unified diff>` (and
    /// `FUGUE_DECK_DIFF_STATUS=<git status --porcelain>`) measures a real diff instead.
    func testShowingALargeDiffCostsLittleMainThreadTime() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let env = ProcessInfo.processInfo.environment
        var input = Self.syntheticDiff(files: 4, hunksPerFile: 4, linesPerHunk: 230)
        if let path = env["FUGUE_DECK_DIFF_FILE"], let diff = try? String(contentsOfFile: path, encoding: .utf8) {
            let status = env["FUGUE_DECK_DIFF_STATUS"].flatMap { try? String(contentsOfFile: $0, encoding: .utf8) } ?? ""
            let files = status.split(separator: "\n").compactMap { line -> DeckGitFileChange? in
                guard line.count > 3 else { return nil }
                return DeckGitFileChange(status: String(line.prefix(2)).trimmingCharacters(in: .whitespaces), path: String(line.dropFirst(3)))
            }
            input = (diff, files)
        }
        let store = DeckStore(autoStart: false)
        store.inspectorTab = .changes
        let (hosting, window) = hostInspector(store)
        defer { window.orderOut(nil); window.contentView = nil }
        settle(hosting, seconds: 0.3)

        let cpu0 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let wall0 = CFAbsoluteTimeGetCurrent()
        store.activeGitStatus = DeckGitStatus(is_repo: true, branch: "main", files: input.files, diff: input.diff)
        hosting.layoutSubtreeIfNeeded()
        hosting.displayIfNeeded()
        let firstPassMs = (CFAbsoluteTimeGetCurrent() - wall0) * 1000
        settle(hosting, seconds: 0.5)
        let cpuMs = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpu0) / 1e6
        let lines = store.parsedDiffFiles.reduce(0) { $0 + $1.hunks.reduce(0) { $0 + $1.lines.count } }
        print("INSPECTOR diff \(store.parsedDiffFiles.count) files, \(lines) lines: first pass \(String(format: "%.0f", firstPassMs)) ms, main-thread CPU incl. 0.5 s settle \(String(format: "%.0f", cpuMs)) ms")
        XCTAssertGreaterThan(lines, 900)
    }

    /// A file's rows: a header per hunk, its first 240 lines and a button for the rest, until
    /// "显示剩余" shows them all. Each row's place follows from the fixed heights.
    func testRowsOfAFileWithAHunkLongerThanTheShownPart() throws {
        let (diff, files) = Self.syntheticDiff(files: 1, hunksPerFile: 2, linesPerHunk: 300)
        let file = try XCTUnwrap(DeckDiffParser.parse(diff: diff, files: files).first)
        let rows = DeckDiffRows(file: file, showAllLines: false)
        XCTAssertEqual(rows.items.count, 2 * (1 + 240 + 1))
        guard case .showRest(let rest) = rows.items[241].kind else { return XCTFail("the button after 240 lines") }
        XCTAssertEqual(rest, 60)
        XCTAssertEqual(rows.top(of: 1), DeckDiffRows.hunkHeaderHeight)
        XCTAssertEqual(rows.totalHeight, 2 * (DeckDiffRows.hunkHeaderHeight + 240 * DeckDiffRows.lineHeight + DeckDiffRows.showRestHeight))
        XCTAssertEqual(Set(rows.items.map(\.id)).count, rows.items.count, "ids are unique")

        let all = DeckDiffRows(file: file, showAllLines: true)
        XCTAssertEqual(all.items.count, 2 * (1 + 300))
        XCTAssertFalse(all.items.contains { if case .showRest = $0.kind { return true } else { return false } })

        // In view: the rows there and some either side, never past the ends.
        let top = rows.window(bodyTop: 0, viewportHeight: 600)
        XCTAssertEqual(top.lowerBound, 0)
        XCTAssertGreaterThanOrEqual(rows.top(of: top.upperBound), 600)
        let middle = rows.window(bodyTop: -3000, viewportHeight: 600)
        XCTAssertLessThanOrEqual(rows.top(of: middle.lowerBound), 3000)
        XCTAssertGreaterThanOrEqual(rows.top(of: middle.upperBound), 3600)
        XCTAssertLessThan(middle.count, 200, "not the whole file")
        XCTAssertEqual(rows.window(bodyTop: 2000, viewportHeight: 600), 0..<0, "below the view")
        XCTAssertEqual(rows.window(bodyTop: -rows.totalHeight - 2000, viewportHeight: 600), 0..<0, "above the view")
        XCTAssertEqual(rows.window(bodyTop: -rows.totalHeight + 100, viewportHeight: 600).upperBound, rows.items.count)
    }

    /// Wide characters and tabs never make a line wider than its estimate: the horizontal scroll
    /// reaches the end of every line.
    func testALinesEstimatedWidthIsNeverShort() {
        func measured(_ text: String) -> CGFloat {
            NSHostingView(rootView: Text(text).font(.system(size: 11.2, design: .monospaced)).fixedSize()).fittingSize.width
        }
        for text in ["let value = compute(42)", "// 新增的注释：说明这一行为什么改动", "\tindented\twith tabs", "emoji ✅🎉 mixed", String(repeating: "x", count: 300)] {
            XCTAssertGreaterThanOrEqual(DeckDiffRows.estimatedWidth(of: text) + 1, measured(text), text)
        }
    }

    /// Scrolled to the middle of a long file, the lines there are drawn: the rows in view are
    /// built as the list scrolls.
    func testScrollingIntoALongFileShowsItsLines() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let (diff, files) = Self.syntheticDiff(files: 1, hunksPerFile: 4, linesPerHunk: 230)
        let store = DeckStore(autoStart: false)
        store.inspectorTab = .changes
        let (hosting, window) = hostInspector(store, size: NSSize(width: 520, height: 700))
        defer { window.orderOut(nil); window.contentView = nil }
        store.activeGitStatus = DeckGitStatus(is_repo: true, branch: "main", files: files, diff: diff)
        settle(hosting, seconds: 0.5)

        let list = try changesList(in: hosting)
        let doc = try XCTUnwrap(list.documentView)
        XCTAssertGreaterThan(doc.bounds.height, 900 * DeckDiffRows.lineHeight, "the body has every row's height")

        XCTAssertGreaterThan(try ink(of: list, in: hosting), 400, "lines are drawn at the top")
        for fraction in [0.35, 0.7] {
            scroll(list, to: fraction, in: hosting)
            XCTAssertGreaterThan(try ink(of: list, in: hosting), 400, "lines are drawn at \(fraction) of the file")
        }
    }

    /// The Changes list's scroll bar tells the truth: the list is as tall at the top as it turns
    /// out to be at its end, so the thumb reaches the bottom of its track exactly when the last
    /// file shows (the user's working tree: a few long diffs, then untracked files with no patch).
    func testTheChangesListIsAsTallAtTheTopAsAtItsEnd() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        // The shape of the working tree the user saw it in: nine files of one to four hunks of 7 to
        // 59 lines.
        var diff = "", files: [DeckGitFileChange] = []
        for (i, hunks) in [[20], [16], [11], [8, 15, 17], [11, 9, 7], [19, 11, 56, 59], [7], [21], [18]].enumerated() {
            var one = ""
            for (h, lines) in hunks.enumerated() {
                let part = Self.syntheticDiff(files: 1, hunksPerFile: 1, linesPerHunk: lines).diff
                let hunk = part[part.range(of: "@@")!.lowerBound...].replacingOccurrences(of: "-10,", with: "-\(10 + h * 80),").replacingOccurrences(of: "+10,", with: "+\(10 + h * 80),")
                one += hunk
            }
            let path = "Sources/Part\(i)/File\(i).swift"
            diff += "diff --git a/\(path) b/\(path)\nindex 1111111..2222222 100644\n--- a/\(path)\n+++ b/\(path)\n" + one
            files.append(DeckGitFileChange(status: "M", path: path))
        }
        files += (0..<4).map { DeckGitFileChange(status: "??", path: "Sources/New/Untracked\($0).swift") }
        // `FUGUE_DECK_DIFF_FILE` / `FUGUE_DECK_DIFF_STATUS` (as above) check a real working tree's.
        let env = ProcessInfo.processInfo.environment
        if let path = env["FUGUE_DECK_DIFF_FILE"], let real = try? String(contentsOfFile: path, encoding: .utf8) {
            diff = real
            let status = env["FUGUE_DECK_DIFF_STATUS"].flatMap { try? String(contentsOfFile: $0, encoding: .utf8) } ?? ""
            files = status.split(separator: "\n").compactMap { line in
                line.count > 3 ? DeckGitFileChange(status: String(line.prefix(2)).trimmingCharacters(in: .whitespaces), path: String(line.dropFirst(3))) : nil
            }
        }
        let store = DeckStore(autoStart: false)
        store.inspectorTab = .changes
        let (hosting, window) = hostInspector(store, size: NSSize(width: 440, height: 760))
        defer { window.orderOut(nil); window.contentView = nil }
        store.activeGitStatus = DeckGitStatus(is_repo: true, branch: "main", files: files, diff: diff)
        settle(hosting, seconds: 0.6)

        let list = try changesList(in: hosting)
        let doc = try XCTUnwrap(list.documentView)
        let atTop = doc.bounds.height
        // To the end, again until the end stops moving (a lazy list measures as it goes).
        var heights: [CGFloat] = [atTop]
        for _ in 0..<6 {
            list.contentView.scroll(to: NSPoint(x: 0, y: max(0, doc.bounds.height - list.contentView.bounds.height)))
            list.reflectScrolledClipView(list.contentView)
            settle(hosting, seconds: 0.3)
            heights.append(doc.bounds.height)
        }
        let atEnd = doc.bounds.height
        XCTAssertEqual(atTop, atEnd, accuracy: 1, "the list's height at the top vs at its end: \(heights)")
        XCTAssertEqual(list.contentView.bounds.maxY, atEnd, accuracy: 1, "scrolled to the end")
        if let scroller = list.verticalScroller {
            XCTAssertEqual(scroller.doubleValue, 1, accuracy: 0.01, "the thumb at the bottom of its track")
        }
    }

    /// "显示剩余 N 行" under a hunk longer than 240 lines opens the rest, for good: not only until the
    /// file is scrolled away and built anew.
    func testShowingTheRestOfALongHunkInTheInspector() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let short = Self.syntheticDiff(files: 20, hunksPerFile: 1, linesPerHunk: 10)
        let long = Self.syntheticDiff(files: 1, hunksPerFile: 1, linesPerHunk: 300)
        let diff = short.diff + long.diff.replacingOccurrences(of: "Module0/File0", with: "Module99/Long")
        let files = short.files + [DeckGitFileChange(status: "M", path: "Sources/Module99/Long.swift")]
        let store = DeckStore(autoStart: false)
        store.inspectorTab = .changes
        let (hosting, window) = hostInspector(store, size: NSSize(width: 520, height: 700))
        defer { window.orderOut(nil); window.contentView = nil }
        store.activeGitStatus = DeckGitStatus(is_repo: true, branch: "main", files: files, diff: diff)
        settle(hosting, seconds: 0.4)

        let list = try changesList(in: hosting)
        let doc = try XCTUnwrap(list.documentView)
        let heightBefore = doc.bounds.height
        scroll(list, to: 1, in: hosting)

        // The button is the accent-coloured text in view.
        hosting.displayIfNeeded()
        let rep = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        var xs: [Int] = [], ys: [Int] = []
        for y in stride(from: rep.pixelsHigh / 4, to: rep.pixelsHigh, by: 1) {
            for x in stride(from: 0, to: rep.pixelsWide / 2, by: 1) {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if c.blueComponent - c.redComponent > 0.35, c.blueComponent - c.greenComponent > 0.2, c.alphaComponent > 0.5 { xs.append(x); ys.append(y) }
            }
        }
        XCTAssertGreaterThan(xs.count, 20, "the button is on screen")
        let scale = CGFloat(rep.pixelsWide) / hosting.bounds.width
        let px = CGFloat(xs.reduce(0, +)) / CGFloat(max(1, xs.count)) / scale
        let py = CGFloat(ys.reduce(0, +)) / CGFloat(max(1, ys.count)) / scale
        let point = hosting.convert(NSPoint(x: px, y: hosting.isFlipped ? py : hosting.bounds.height - py), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
            window.sendEvent(event)
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        settle(hosting, seconds: 0.4)
        XCTAssertEqual(doc.bounds.height - heightBefore, 60 * DeckDiffRows.lineHeight - DeckDiffRows.showRestHeight, accuracy: 1,
                       "the other 60 lines opened in place of the button")
        let heightAfter = doc.bounds.height
        scroll(list, to: 0, in: hosting)
        XCTAssertEqual(doc.bounds.height, heightAfter, "the lines are gone with the file's card")
        scroll(list, to: 1, in: hosting)
        XCTAssertGreaterThan(try ink(of: list, in: hosting), 400)
    }

    // MARK: Many files

    /// A folder with thousands of changed files (2026-12-22: 7476, after which Agents hung for half a
    /// minute and aborted: every file was built). Only those in view are, and the list is as tall as
    /// all of them.
    func testThousandsOfChangedFilesShowWithFewBuilt() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        var (diff, files) = Self.syntheticDiff(files: 3000, hunksPerFile: 1, linesPerHunk: 10)
        files += (0..<50).map { DeckGitFileChange(status: "??", path: "Sources/New/Untracked\($0).swift") }
        let store = DeckStore(autoStart: false)
        defer { store.shutdownAllTransports() }
        store.inspectorTab = .changes
        let (hosting, window) = hostInspector(store, size: NSSize(width: 440, height: 760))
        defer { window.orderOut(nil); window.contentView = nil }
        settle(hosting, seconds: 0.2)

        var last = Date(), longestStall = 0.0
        func turn() {
            settle(hosting, seconds: 0.01)
            longestStall = max(longestStall, Date().timeIntervalSince(last))
            last = Date()
        }
        store.activeGitStatus = DeckGitStatus(is_repo: true, branch: "main", files: files, diff: diff)
        diff = ""
        let deadline = Date().addingTimeInterval(60)
        while store.parsedDiffFiles.count < 3050, Date() < deadline { turn() }
        for _ in 0..<20 { turn() }
        XCTAssertEqual(store.parsedDiffFiles.count, 3050)
        // A thousand files took 18 s when all of them were built.
        XCTAssertLessThan(longestStall, 3, "the main thread was held up")

        let list = try changesList(in: hosting)
        let modified = 31 + 1 + DeckDiffRows.hunkHeaderHeight + 10 * DeckDiffRows.lineHeight + scrollBarHeight + 10
        let all = 10 + 3000 * modified + 50 * (31 + 1 + 34 + 10)
        XCTAssertEqual(height(list), all)
        for fraction in [0, 0.5, 1] as [CGFloat] {
            scroll(list, to: fraction, in: hosting)
            XCTAssertGreaterThan(try ink(of: list, in: hosting), 200, "files are drawn at \(fraction) of the list")
            XCTAssertLessThan(scrollViews(in: hosting).count, 30, "files far from the view are built")
            XCTAssertEqual(height(list), all)
        }

        // At the end, the list becomes much shorter: what is there now shows.
        store.setAllDiffFilesCollapsed(true)
        settle(hosting, seconds: 0.4)
        XCTAssertEqual(height(list), 10 + 3050 * (31 + 10))
        XCTAssertGreaterThan(try ink(of: list, in: hosting), 200, "nothing shows after collapsing all")
        scroll(list, to: 1, in: hosting)
        store.inspectorFilterText = "module7/"
        settle(hosting, seconds: 0.4)
        XCTAssertEqual(height(list), 10 + 31 + 10)
        XCTAssertGreaterThan(try ink(of: list, in: hosting), 50, "nothing shows after filtering")
        store.inspectorFilterText = ""
        store.setAllDiffFilesCollapsed(false)
        settle(hosting, seconds: 0.4)
        XCTAssertEqual(height(list), all)
        XCTAssertGreaterThan(try ink(of: list, in: hosting), 200, "nothing shows after expanding all")
    }

    /// The list's height is worked out before its files are built, and everything in it, once built,
    /// takes just that room: the scroll bar would jump otherwise.
    func testEverythingBuiltIsAsTallAsTheListSays() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        for wraps in [false, true] {
            let store = DeckStore(autoStart: false)
            defer { store.shutdownAllTransports() }
            store.inspectorTab = .changes
            store.diffWrapLines = wraps
            let (hosting, window) = hostInspector(store, size: NSSize(width: 436, height: 760))
            defer { window.orderOut(nil); window.contentView = nil }
            store.activeGitStatus = Self.everyKindOfChange()
            settle(hosting, seconds: 0.5)
            let list = try changesList(in: hosting)

            // A view as tall as the whole list, in the same window: all of it is built there, and
            // nothing scrolls, so it has no scroll bar of its own beside the files.
            let whole = NSHostingView(rootView: DeckInspectorView(store: store, palette: .light))
            whole.frame = NSRect(x: 0, y: 0, width: list.contentView.bounds.width, height: 20_000)
            hosting.addSubview(whole)
            settle(hosting, seconds: 0.5)
            let allBuilt = height(try changesList(in: whole))
            XCTAssertGreaterThan(allBuilt, 5000)
            XCTAssertLessThan(allBuilt, 19_000, "not all of it is built")
            whole.removeFromSuperview()

            for fraction in [0, 0.35, 0.6, 1] as [CGFloat] {
                scroll(list, to: fraction, in: hosting)
                XCTAssertEqual(height(list), allBuilt, "wrapping \(wraps), at \(fraction) of the list")
            }
        }
    }

    // MARK: Lines that wrap

    /// A wrapped line's height is known before it is built. The first lines here are ones Core Text
    /// breaks into a row less than SwiftUI.
    func testWrappedLinesAreAsTallAsSwiftUIMakesThem() {
        let lines = [
            "        self.wait(\"document.querySelector('#deck .dw-list .dw-row')\", 30)",
            "            let index = before.lazy.compactMap { store.index(of: $0) }.first.map { $0 + 1 } ?? 0",
            "    let earlier = if more { kept[0].at } else { None };",
            "short",
            "",
            "\t\t\tlet value = something(\twith tabs\tinside, and more words, and more words, and more words)",
            "// 新增的注释：说明这一行为什么改动，以及它和上面的代码有什么关系，还有后面的影响，直到需要折成好几行",
            "🎉 done ✅ ok 🚀 launch 🔥 hot 🎉 done ✅ ok 🚀 launch 🔥 hot 🎉 done ✅ ok 🚀 launch",
            String(repeating: "x", count: 400),
            "word " + String(repeating: "y", count: 90) + " word",
        ]
        for width in [190.5, 333.5, 617.5] as [CGFloat] {
            let wrap = DeckDiffWrap(width: width)
            for line in lines {
                let text = Text(line.isEmpty ? " " : line).font(.system(size: 11.2, design: .monospaced)).fixedSize(horizontal: false, vertical: true)
                let built = NSHostingView(rootView: text.padding(.vertical, 2).frame(width: width, alignment: .leading)).fittingSize.height
                XCTAssertEqual(wrap.height(of: line), built, "\(width) pt: \(line)")
                XCTAssertEqual(wrap.height(of: line), built, "asked again")
            }
        }
    }

    /// Lines that wrap follow the panel's width both ways: a width given to them once kept the cards
    /// from getting narrower again.
    func testWrappedLinesFollowANarrowerPanel() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let store = DeckStore(autoStart: false)
        defer { store.shutdownAllTransports() }
        store.inspectorTab = .changes
        store.diffWrapLines = true
        let hosting = NSHostingView(rootView: DeckInspectorView(store: store, palette: .light))
        let window = NSWindow(contentRect: NSRect(x: -30_000, y: -30_000, width: 600, height: 700), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil }
        store.activeGitStatus = Self.everyKindOfChange()
        settle(hosting, seconds: 0.5)
        let list = try changesList(in: hosting)
        let wide = height(list)
        XCTAssertEqual(list.documentView?.bounds.width, list.contentView.bounds.width)
        window.setContentSize(NSSize(width: 360, height: 700))
        settle(hosting, seconds: 0.5)
        XCTAssertEqual(list.documentView?.bounds.width, list.contentView.bounds.width, "the cards stayed wider than the panel")
        XCTAssertLessThan(list.contentView.bounds.width, 361)
        XCTAssertGreaterThan(height(list), wide, "narrower lines take more rows")
        window.setContentSize(NSSize(width: 600, height: 700))
        settle(hosting, seconds: 0.5)
        XCTAssertEqual(height(list), wide)
    }

    /// Working out where each line breaks takes too long for a very long diff: it scrolls sideways
    /// whatever the setting, until the filter leaves less of it.
    func testAVeryLongDiffDoesNotWrap() throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let (diff, files) = Self.syntheticDiff(files: 101, hunksPerFile: 1, linesPerHunk: 100)
        let parsed = DeckDiffParser.parse(diff: diff, files: files)
        XCTAssertFalse(DeckDiffCards.canWrap(parsed))
        XCTAssertTrue(DeckDiffCards.canWrap(Array(parsed.prefix(100))))

        let store = DeckStore(autoStart: false)
        defer { store.shutdownAllTransports() }
        store.inspectorTab = .changes
        store.diffWrapLines = true
        let (hosting, window) = hostInspector(store, size: NSSize(width: 440, height: 760))
        defer { window.orderOut(nil); window.contentView = nil }
        store.activeGitStatus = DeckGitStatus(is_repo: true, branch: "main", files: files, diff: diff)
        let deadline = Date().addingTimeInterval(20)
        while store.parsedDiffFiles.isEmpty, Date() < deadline { settle(hosting, seconds: 0.02) }
        settle(hosting, seconds: 0.3)
        XCTAssertGreaterThan(scrollViews(in: hosting).count, 1, "each file's lines scroll sideways")
        store.inspectorFilterText = "module7/"
        settle(hosting, seconds: 0.3)
        XCTAssertEqual(scrollViews(in: hosting).count, 1, "these wrap: only the list scrolls")
    }

    // MARK: Where the files are

    /// A scroll bar that is always there takes room below the lines of a file wider than its card,
    /// and of no other.
    func testAScrollBarThatIsAlwaysThereTakesItsRoom() {
        let short = "diff --git a/a.txt b/a.txt\n--- a/a.txt\n+++ b/a.txt\n@@ -1,1 +1,1 @@\n-a\n+b\n"
        let wide = "diff --git a/b.txt b/b.txt\n--- a/b.txt\n+++ b/b.txt\n@@ -1,0 +1,1 @@\n+" + String(repeating: "x", count: 60) + "\n"
        let files = DeckDiffParser.parse(diff: short + wide)
        func heights(width: CGFloat, bar: CGFloat, wraps: Bool = false) -> [CGFloat] {
            let tops = DeckDiffCards(.init(files: files, width: width, wraps: wraps, scrollBarHeight: bar)).tops
            return zip(tops.dropFirst(), tops).map { $0 - $1 - DeckDiffCards.spacing }
        }
        XCTAssertEqual(heights(width: 416, bar: 0), [90, 72])
        XCTAssertEqual(heights(width: 416, bar: 17), [90, 89])
        XCTAssertEqual(heights(width: 600, bar: 17), [90, 72], "wide enough for all of it")
        XCTAssertEqual(heights(width: 416, bar: 17, wraps: true), [90, 86], "a second row, and nothing scrolls sideways")
    }

    /// A layout made after another one keeps what it can of it, and is the same as one made anew.
    func testALayoutAfterAnotherIsTheSameAsANewOne() {
        let status = Self.everyKindOfChange()
        let files = DeckDiffParser.parse(diff: status.diff, files: status.files)
        let edited = DeckDiffParser.parse(diff: status.diff.replacingOccurrences(of: "context1 = value(1)", with: "context1 = value(1) + a + longer + line + than + it + was + before + and + one + more"), files: status.files)
        let long = files.first { $0.path == "Long.swift" }!.id
        let steps: [DeckDiffCards.Input] = [
            .init(files: files, width: 416, scrollBarHeight: 17),
            .init(files: files, collapsed: [files[1].id], width: 416, scrollBarHeight: 17),
            .init(files: edited, collapsed: [files[1].id], width: 416, scrollBarHeight: 17),
            .init(files: edited, width: 416, scrollBarHeight: 0),
            .init(files: Array(edited.dropFirst()), width: 416, scrollBarHeight: 17),
            .init(files: files, width: 416, scrollBarHeight: 17),
            .init(files: files, showingAllLines: [long], width: 416, scrollBarHeight: 17),
            .init(files: files, showingAllLines: [long], width: 416, wraps: true, scrollBarHeight: 17),
            .init(files: edited, showingAllLines: [long], width: 416, wraps: true, scrollBarHeight: 17),
            .init(files: edited, width: 300, wraps: true),
            .init(files: Array(edited.prefix(2)), width: 300, wraps: true),
            .init(),
            .init(files: files, width: 300),
        ]
        var last: DeckDiffCards?
        for (i, step) in steps.enumerated() {
            let cards = DeckDiffCards(step, after: last), anew = DeckDiffCards(step)
            XCTAssertEqual(cards.tops, anew.tops, "step \(i)")
            for top in stride(from: 0, through: anew.totalHeight, by: 900) as StrideThrough<CGFloat> {
                XCTAssertEqual(cards.built(scrollTop: top, viewportHeight: 700), anew.built(scrollTop: top, viewportHeight: 700), "step \(i) at \(top)")
            }
            for card in step.files.indices {
                XCTAssertEqual(cards.rows(of: card)?.tops, anew.rows(of: card)?.tops, "step \(i), file \(card)")
                XCTAssertEqual(cards.rows(of: card)?.contentWidth, anew.rows(of: card)?.contentWidth, "step \(i), file \(card)")
                XCTAssertEqual(cards.rows(of: card)?.items.map(\.id), anew.rows(of: card)?.items.map(\.id), "step \(i), file \(card)")
            }
            last = cards
        }
    }

    /// The files built are those in view and some either side, whichever part of the list that is.
    func testTheFilesBuiltAreThoseInView() throws {
        let (diff, changes) = Self.syntheticDiff(files: 200, hunksPerFile: 1, linesPerHunk: 10)
        let files = DeckDiffParser.parse(diff: diff, files: changes)
        let cards = DeckDiffCards(.init(files: files))
        for top in stride(from: -100, through: cards.totalHeight, by: 777) as StrideThrough<CGFloat> {
            let built = cards.built(scrollTop: top, viewportHeight: 700)
            let shown = min(max(top, 0), cards.totalHeight - 700)
            let first = try XCTUnwrap(built.first), last = try XCTUnwrap(built.last)
            XCTAssertEqual(built.map(\.index), Array(first.index...last.index))
            XCTAssertEqual(first.id, files[first.index].id)
            XCTAssertLessThanOrEqual(cards.tops[first.index], max(shown, 10), "at \(top)")
            XCTAssertGreaterThanOrEqual(cards.tops[last.index + 1], shown + 700, "at \(top)")
            XCTAssertLessThan(built.count, 12)
            for card in built where cards.tops[card.index + 1] > shown && cards.tops[card.index] < shown + 700 {
                XCTAssertEqual(card.rows, 0..<11, "the lines of a file in view")
            }
        }
        // The list has just become shorter (all collapsed): what its end shows, at once.
        let end = cards.built(scrollTop: cards.totalHeight - 700, viewportHeight: 700)
        XCTAssertEqual(cards.built(scrollTop: cards.totalHeight + 50_000, viewportHeight: 700), end)
        XCTAssertTrue(DeckDiffCards(.init()).built(scrollTop: 0, viewportHeight: 700).isEmpty)
    }
}
