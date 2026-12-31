import AppKit
import SwiftUI

/// The conversation's rows in an AppKit scroll view: each row a SwiftUI view in a hosting view of
/// its own, placed by Deck at heights it measured.
///
/// Until 2026-12-12 the rows were items of a SwiftUI `LazyVStack`. It froze Deck several times
/// (2026-12-04, three times on 2026-12-12): the main thread at 100 % inside SwiftUI's lazy layout
/// (`LazyLayoutViewCache.commitPlacedSubviews` continuing the transaction with
/// `AllItemsPhaseMutation`, `signalPrefetch` queueing another), never back in the run loop. The
/// lazy stack placed rows on an estimate of their heights, and a viewport near an estimated end
/// that moved could keep it re-placing; Deck carried a scroll bridge of guesses around that
/// estimate (a bottom sentinel, blank-viewport recoveries, a cover while placing).
///
/// Here nothing is estimated where it is seen. Before anything is drawn, `layoutRows()` measures every
/// row the viewport (and a margin around it) reaches, at the width the rows are laid out at,
/// and places them; the heights are kept per row and width. Rows further away count with an
/// estimate until they are reached. Every placement is one synchronous AppKit pass with a fixed
/// end: rows on screen are measured, so where the conversation ends is known, and the viewport
/// goes there directly. When rows above the viewport change height (measured for the first time,
/// re-wrapped, grown), the row being read stays where it is on screen.
@MainActor
final class DeckConversationListView: NSScrollView {
    /// One row: a stable id, the space above it, and its view.
    struct Item {
        let id: String
        /// Space between this row and the one above (none for the first row).
        var gapAbove: CGFloat = 20
        /// Rough height before it is measured, at a row width.
        var estimate: (CGFloat) -> CGFloat = { _ in 120 }
        /// What it shows is shown the same by `other` (same id): the height measured stays right.
        var sameContent: (Item) -> Bool = { _ in false }
        /// Its view as built would be built the same (environment-like inputs included); a built
        /// row whose view differs is given the new one.
        var sameView: (Item) -> Bool = { _ in false }
        /// The data compared by the two checks above.
        var payload: Any? = nil
        /// The message the row shows (part of), when the rows are a conversation's.
        var messageID: String? = nil
        let view: () -> AnyView
    }

    /// Where the viewport goes on the next pass.
    enum Placement: Equatable {
        /// The end of the conversation, and it stays there as rows change (following).
        case bottom
        /// `offset` points below the top of the row `id` at the viewport top (once; then the
        /// reader's row is kept as rows change).
        case row(id: String, offset: CGFloat)
        /// `offsetFromTop` points from the document's top (once).
        case offset(CGFloat)
    }

    final class DocumentView: NSView {
        weak var list: DeckConversationListView?
        override var isFlipped: Bool { true }
        override func layout() {
            super.layout()
            list?.layoutRows()
        }
    }

    /// A row's hosting view. It reports when its content changes size (a part expanded or
    /// collapsed, an image loaded): the row is measured again before the next frame. SwiftUI
    /// does not call `invalidateIntrinsicContentSize` for a change of the content's own state;
    /// it lays the hosting view out again, where the new size is read.
    final class RowHost: NSHostingView<AnyView> {
        var rowID = ""
        weak var list: DeckConversationListView?
        var isConfiguring = false

        override func layout() {
            super.layout()
            guard !isConfiguring else { return }
            list?.rowLaidOut(rowID, height: intrinsicContentSize.height)
        }

        /// A wheel event that is the conversation's comes to the row itself, not to a scroll view
        /// in it (a wide table, a code block): the row passes it up to the list, as it does over
        /// plain text (see `DeckNestedScrollRouting`).
        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let hit = super.hitTest(point) else { return nil }
            if hit !== self, list?.wheelEventIsTheList() == true { return self }
            return hit
        }
    }

    let document = DocumentView()
    /// The selection's mouse view: behind the rows, the size of the document.
    let selectionHost = DeckMessageSelectionHostView()

    private(set) var items: [Item] = []
    private var indexByID: [String: Int] = [:]
    /// Measured heights by row id, with the width they were measured at.
    private var measured: [String: (width: CGFloat, height: CGFloat)] = [:]
    /// Rows whose content changed since they were measured.
    private var dirty: Set<String> = []
    /// Built rows, by id; the ones away from the viewport are out of the document.
    private var hosts: [String: RowHost] = [:]
    private var hostUse: [String: Int] = [:]
    private var useClock = 0
    /// Tops of the rows in the document, from the heights known (measured or estimated).
    private var tops: [CGFloat] = []
    /// The rows `tops` was computed for: `items` can change before the next pass (`setItems`),
    /// and what is read between passes (the reader's row, a row's top) is the layout on screen.
    private var laidOutIDs: [String] = []
    private var laidOutIndex: [String: Int] = [:]
    private var heightsUsed: [CGFloat] = []
    private(set) var contentHeight: CGFloat = 0

    /// The width rows are laid out at (it follows the column once that settles).
    var rowWidth: CGFloat = 600 {
        willSet {
            // The reader's row as laid out at the old width: the rows re-wrap around it.
            guard abs(newValue - rowWidth) > 0.25, carriedAnchor == nil, placement == nil, !isPinnedToBottom,
                  let anchor = readerAnchor(at: contentView.bounds.minY) else { return }
            carriedAnchor = (laidOutIDs[anchor.index], anchor.offset)
        }
        didSet {
            guard abs(rowWidth - oldValue) > 0.25 else { return }
            // Re-wrapped: the row easing to a height measured at the old width takes its new one.
            if growth != nil { endGrowth() }
            document.needsLayout = true
        }
    }
    var leadingInset: CGFloat = 26
    var topInset: CGFloat = 22
    /// Wraps each row's view (environment, selection coordinate space).
    var decorate: ((AnyView, String) -> AnyView)?

    /// Built and kept around the viewport, above and below it.
    static let margin: CGFloat = 600
    /// A conversation opens with the rows on screen; the ones in the margin, which nobody sees
    /// yet, are built this long after, once that frame is on screen: they are up to half of what
    /// opening costs. A scroll before then builds them at once.
    static let marginDelay: TimeInterval = 0.05
    /// When that is; nil: every pass builds the margin.
    private var marginDue: CFTimeInterval?
    var marginWaits: Bool { marginDue != nil }
    /// The wait is over: the next pass builds the margin.
    private var addsMargin = false
    /// In the pass that builds the rows around a conversation that just opened. The ones above
    /// the screen take their own heights in it: the viewport moves in the document, and nothing
    /// moves on screen.
    var isAddingMargin: Bool { isTiling && addsMargin }
    /// None of the rows shown before is among the ones to show: a conversation opens, or its
    /// transcript takes the place of the loading line.
    private var opensNext = false
    /// Where the last pass left the viewport: anywhere else, something scrolled it.
    private var placedOffset: CGFloat = 0
    /// Built rows kept out of the document for when they come back.
    static let keptRows = 160

    private(set) var placement: Placement? = .bottom
    /// Following the end: rows changing keep the viewport there.
    private(set) var isPinnedToBottom = true
    /// A row to keep where it is on screen through the next height changes (expand/collapse).
    private var heldRow: (id: String, offset: CGFloat, until: Date)?
    /// A collapse asked for from below what it folds (`keepRowInPlace`).
    private var pendingCollapse: (id: String, offset: CGFloat, height: CGFloat, interim: CGFloat, until: Date)?

    /// A row opening in place (`Growth`): it eases to its new height, frame by frame.
    private var growth: Growth?
    /// What a row looked like on screen when the reader asked it to open (`keepRowInPlace`).
    private var pendingOpen: (id: String, picture: Picture, until: Date)?
    private var growthLink: CADisplayLink?
    /// Steps the growth when the list is on no screen (a display link does not fire there).
    private var growthTimer: Timer?
    /// The old picture of what follows the opening, moving down with it.
    private var growthOverlay: PictureView?
    private var growthCrop: (from: CGFloat, image: NSImage?, height: CGFloat)?
    /// How long a row takes to its new height (tests lengthen it to watch it).
    static var growthDuration: CFTimeInterval = 0.2

    /// A row opened in place (a tool call's output, a thought, more steps, more lines of a diff)
    /// shows its new height over `growthDuration`: what is above the opening stays still, the part
    /// opened shows from its top down, and what follows it, in the row and below it, moves down
    /// with it. The row is laid out at its new height at once; it shows its new layout down to the
    /// opening's edge, and a picture of what followed the opening, taken before it opened, under
    /// that edge. SwiftUI animating it instead moved the whole row: its hosting view took the new
    /// height at once while the content's height still animated, and the content, centred in the
    /// view, started half the change lower and slid back up. A collapse is immediate.
    struct Growth {
        let id: String
        let from: CGFloat
        let to: CGFloat
        let start: CFTimeInterval
        let duration: CFTimeInterval
        /// The row on screen before it opened.
        let picture: Picture?
        /// Where what moves down starts, in the row before it opened; nil until found.
        var split: CGFloat?

        func height(at now: CFTimeInterval) -> CGFloat {
            let t = duration > 0 ? min(1, max(0, (now - start) / duration)) : 1
            // Ease in and out.
            let eased = t < 0.5 ? 2 * t * t : 1 - pow(-2 * t + 2, 2) / 2
            return from + (to - from) * CGFloat(eased)
        }

        func isDone(at now: CFTimeInterval) -> Bool { now - start >= duration }
    }

    /// Part of a row as drawn: its rows `top..<bottom` (points from the row's top).
    struct Picture {
        let image: NSBitmapImageRep
        let top: CGFloat
        let bottom: CGFloat
        /// Where the part opens, as the row reported it (`DeckOpening`).
        var opensAt: CGFloat? = nil
    }

    /// A picture placed over the rows; it takes no clicks.
    final class PictureView: NSImageView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
    private var isTiling = false
    /// The reader's row before the rows last changed (`setItems`), kept for the next pass.
    private var carriedAnchor: (id: String, offset: CGFloat)?
    /// A pass is moving the viewport (not the user, not a caller).
    var isLayingOut: Bool { isTiling }
    /// The user is scrolling (live scroll, wheel): the viewport is theirs.
    var isUserScrolling: () -> Bool = { false }

    /// After a pass that applied a requested placement.
    var onPlaced: ((Placement) -> Void)?
    /// Every scroll wheel event in the list's window, before it is delivered (a mouse wheel
    /// posts no live-scroll notifications).
    var onScrollWheel: ((NSEvent) -> Void)?
    private var wheelRouting = DeckNestedScrollRouting()
    /// The wheel event being delivered, when it is the conversation's.
    private var wheelEventToList: NSEvent?
    nonisolated(unsafe) private var wheelMonitor: Any?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        drawsBackground = false
        hasVerticalScroller = true
        hasHorizontalScroller = false
        autohidesScrollers = true
        verticalScrollElasticity = .automatic
        horizontalScrollElasticity = .none
        document.list = self
        document.frame = NSRect(x: 0, y: 0, width: frameRect.width, height: 0)
        selectionHost.frame = document.bounds
        selectionHost.autoresizingMask = [.width, .height]
        document.addSubview(selectionHost)
        documentView = document
        contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(clipBoundsChanged), name: NSView.boundsDidChangeNotification, object: contentView)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit {
        NotificationCenter.default.removeObserver(self)
        if let wheelMonitor { NSEvent.removeMonitor(wheelMonitor) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            if let wheelMonitor { NSEvent.removeMonitor(wheelMonitor) }
            wheelMonitor = nil
        } else if wheelMonitor == nil {
            wheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                let delivered = MainActor.assumeIsolated { self?.routeScrollWheel(event) ?? true }
                return delivered ? event : nil
            }
        }
    }

    // MARK: Scroll wheel over rows

    /// A scroll wheel event in the list's window, before AppKit delivers it. Over a scroll view
    /// nested in a row, a motion that view cannot make (up or down over a wide table or code
    /// block) is the conversation's: the row under the pointer takes the event in AppKit's hit
    /// test and passes it up to the list. AppKit then keeps the rest of the gesture there, its
    /// momentum included. Returns whether the event goes on to AppKit: not a touch-down held back
    /// over a nested scroll view until the gesture moves.
    private func routeScrollWheel(_ event: NSEvent) -> Bool {
        guard let window, event.window === window else { return true }
        wheelEventToList = nil
        onScrollWheel?(event)
        let decision = wheelRouting.route(phase: event.phase, momentumPhase: event.momentumPhase,
                                          dx: event.scrollingDeltaX, dy: event.scrollingDeltaY) {
            nestedScrollView(at: event.locationInWindow)
        }
        switch decision {
        case .asDelivered: return true
        case .list: wheelEventToList = event; return true
        case .held: return false
        }
    }

    /// The wheel event AppKit is delivering is the conversation's (`routeScrollWheel`).
    fileprivate func wheelEventIsTheList() -> Bool {
        guard let taken = wheelEventToList, let current = NSApp.currentEvent else { return false }
        return current === taken
            || (current.type == .scrollWheel && current.timestamp == taken.timestamp && current.phase == taken.phase
                && current.momentumPhase == taken.momentumPhase)
    }

    /// What the scroll view nested in a row under `locationInWindow` can scroll; nil when the
    /// pointer is not over one (plain text, or outside the list).
    private func nestedScrollView(at locationInWindow: NSPoint) -> DeckNestedScrollRouting.Inner? {
        guard bounds.contains(convert(locationInWindow, from: nil)),
              let root = window?.contentView?.superview ?? window?.contentView,
              var view = root.hitTest(locationInWindow) else { return nil }
        var inner: NSScrollView?
        while view !== self {
            if inner == nil, let scrollView = view as? NSScrollView { inner = scrollView }
            guard let up = view.superview else { return nil }
            view = up
        }
        guard let inner, let document = inner.documentView else { return nil }
        let viewport = inner.contentView.bounds.size
        let content = document.frame.size
        return .init(scrollsHorizontally: content.width > viewport.width + 0.5,
                     scrollsVertically: content.height > viewport.height + 0.5)
    }

    @objc private func clipBoundsChanged() {
        guard !isTiling else { return }
        if abs(contentView.bounds.minY - placedOffset) > 0.5 { endMarginWait() }
        // Scrolled to where rows may not be built yet: built before the frame is drawn.
        document.needsLayout = true
    }

    override func tile() {
        super.tile()
        noteWidth(contentView.bounds.width)
        document.needsLayout = true
    }

    private var lastWidth: CGFloat = 0
    private var scrollerRevealWork: DispatchWorkItem?

    /// While the column's width changes (a panel edge dragged, the window resized) the rows keep
    /// their wrapping, then re-wrap at once; heights of rows not measured at the new width are
    /// estimates until then. The scroll bar, sized from them, is hidden until the width settles.
    private func noteWidth(_ width: CGFloat) {
        defer { lastWidth = width }
        guard lastWidth > 0, abs(width - lastWidth) > 0.5, let scroller = verticalScroller else { return }
        scroller.alphaValue = 0
        scrollerRevealWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let scroller = self?.verticalScroller else { return }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                scroller.animator().alphaValue = 1
            }
        }
        scrollerRevealWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: work)
    }

    // MARK: Rows

    /// How many times the conversation handed the rows over (each time SwiftUI updated it):
    /// tests check that something beside it (a file drag over the composer) does not refresh it.
    private(set) var itemUpdates = 0
    /// How many times a row was measured: tests check that a row is laid out for it once.
    private(set) var rowMeasurements = 0

    /// The rows to show. Rows whose content is unchanged keep their measured height; the rest
    /// are measured again when the viewport reaches them.
    func setItems(_ newItems: [Item]) {
        itemUpdates &+= 1
        var newIndex: [String: Int] = [:]
        newIndex.reserveCapacity(newItems.count)
        for (i, item) in newItems.enumerated() where newIndex[item.id] == nil { newIndex[item.id] = i }
        // The reader's row as laid out now, before rows come or go above it: the first row on
        // screen that stays (the earlier-turns button goes when the start is reached).
        if carriedAnchor == nil, placement == nil, !isPinnedToBottom,
           let anchor = readerAnchor(at: contentView.bounds.minY, keeping: { newIndex[$0] != nil }) {
            carriedAnchor = (laidOutIDs[anchor.index], anchor.offset)
        }
        var keepsRows = false
        for item in newItems {
            guard let oldIndex = indexByID[item.id] else {
                // A new row: not measured yet.
                continue
            }
            let old = items[oldIndex]
            let host = hosts[item.id]
            let same = item.sameContent(old)
            if same { keepsRows = true }
            if !same {
                dirty.insert(item.id)
                if let host { configure(host, with: item) }
            } else if let host, !item.sameView(old) {
                configure(host, with: item)
                // Environment only, as a rule; measured again all the same, it costs a layout of a row on screen.
                dirty.insert(item.id)
            }
        }
        // Rows gone: their views and heights go too.
        if let id = growth?.id, newIndex[id] == nil { endGrowth() }
        for (id, host) in hosts where newIndex[id] == nil {
            host.removeFromSuperview()
            hosts[id] = nil
            hostUse[id] = nil
        }
        if measured.count > newItems.count * 2 + 200 {
            measured = measured.filter { newIndex[$0.key] != nil }
        }
        items = newItems
        indexByID = newIndex
        if !keepsRows { opensNext = true }
        document.needsLayout = true
    }

    private func configure(_ host: RowHost, with item: Item) {
        host.isConfiguring = true
        host.rootView = rootView(for: item)
        host.isConfiguring = false
    }

    private func rootView(for item: Item) -> AnyView {
        let content = decorate?(item.view(), item.id) ?? item.view()
        return AnyView(
            content
                .frame(width: max(1, rowWidth), alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxHeight: .infinity, alignment: .top)
        )
    }

    /// The row's view, in the document (called in a pass, once `tops` is known).
    ///
    /// A row goes into the document before it gets its content and is measured. SwiftUI lays a
    /// view outside a window out at a scale of 1: measured there, a row was up to 3 pt off the
    /// height it had on screen, and all of it was laid out a second time once it was in, half of
    /// what opening a conversation cost.
    private func host(for index: Int) -> RowHost {
        let item = items[index]
        useClock &+= 1
        hostUse[item.id] = useClock
        let built = hosts[item.id]
        let host = built ?? RowHost(rootView: AnyView(EmptyView()))
        if host.superview !== document {
            // About where it goes: its place and height are exact at the end of the pass.
            let frame = NSRect(x: leadingInset, y: tops[index], width: max(1, rowWidth), height: heightsUsed[index])
            if host.frame != frame { host.frame = frame }
            document.addSubview(host, positioned: .above, relativeTo: selectionHost)
        }
        guard built == nil else { return host }
        host.sizingOptions = [.intrinsicContentSize]
        host.rowID = item.id
        host.list = self
        configure(host, with: item)
        hosts[item.id] = host
        return host
    }

    /// The row's height at the current width: measured now, in the document, if it is not known.
    private func measure(_ index: Int) -> CGFloat {
        let item = items[index]
        let host = host(for: index)
        if let m = measured[item.id], abs(m.width - rowWidth) < 0.25, !dirty.contains(item.id) { return m.height }
        if let m = measured[item.id], abs(m.width - rowWidth) >= 0.25 {
            // Re-wrapped at the new width: its view takes the width.
            configure(host, with: item)
        }
        rowMeasurements &+= 1
        let height = max(0, host.intrinsicContentSize.height.isFinite ? host.intrinsicContentSize.height : host.fittingSize.height)
        measured[item.id] = (rowWidth, height)
        dirty.remove(item.id)
        return height
    }

    private func knownHeight(_ index: Int, at now: CFTimeInterval = CACurrentMediaTime()) -> CGFloat {
        let item = items[index]
        if let growth, growth.id == item.id { return growth.height(at: now) }
        if let m = measured[item.id] {
            if abs(m.width - rowWidth) < 0.25 { return m.height }
            // Measured at another width: scaled as text re-wraps.
            return max(20, m.height * m.width / max(1, rowWidth)).rounded()
        }
        // Whole points: a row placed under it keeps to the display's pixels.
        return item.estimate(rowWidth).rounded()
    }

    private func isMeasured(_ index: Int) -> Bool {
        let item = items[index]
        guard let m = measured[item.id] else { return false }
        return abs(m.width - rowWidth) < 0.25 && !dirty.contains(item.id)
    }

    private func recomputeTops() {
        tops.removeAll(keepingCapacity: true)
        let before = laidOutIDs
        laidOutIDs = items.map(\.id)
        defer { if laidOutIDs != before { selectionHost.selection?.rowsChanged() } }
        laidOutIndex = indexByID
        heightsUsed.removeAll(keepingCapacity: true)
        let now = CACurrentMediaTime()
        var y = topInset
        for (i, item) in items.enumerated() {
            if i > 0 { y += item.gapAbove }
            tops.append(y)
            let h = knownHeight(i, at: now)
            heightsUsed.append(h)
            y += h
        }
        contentHeight = y
    }

    /// Row `i` has this height: what is below it moves.
    private func setHeight(_ height: CGFloat, of i: Int) {
        let change = height - heightsUsed[i]
        guard change != 0 else { return }
        heightsUsed[i] = height
        for below in tops.indices[(i + 1)...] { tops[below] += change }
        contentHeight += change
    }

    /// The first row whose bottom is below `y`.
    private func rowIndex(at y: CGFloat) -> Int? {
        guard !tops.isEmpty else { return nil }
        var lo = 0, hi = tops.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if tops[mid] + heightsUsed[mid] <= y { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    private func rows(from minY: CGFloat, to maxY: CGFloat) -> Range<Int> {
        guard let first = rowIndex(at: minY) else { return 0..<0 }
        var last = first
        while last + 1 < tops.count, tops[last + 1] < maxY { last += 1 }
        return first..<(last + 1)
    }

    private var viewportHeight: CGFloat { contentView.bounds.height }
    private var maxOffset: CGFloat { max(0, contentHeight - viewportHeight) }

    // MARK: The pass

    /// Measures and places the rows the viewport reaches, and puts the viewport where it goes.
    /// Runs in AppKit's layout, before the frame is drawn; one pass, with an end.
    func layoutRows() {
        // Not on screen yet (no window, no height): a placement waits for the first real pass.
        guard !isTiling, window != nil, contentView.bounds.height > 1 else { return }
        isTiling = true
        defer {
            isTiling = false
            addsMargin = false
        }
        let clip = contentView
        let current = clip.bounds.minY
        let viewH = viewportHeight
        let requested = placement
        let wasEmpty = tops.isEmpty
        let opens = opensNext && !items.isEmpty && growth == nil && Self.marginCanWait(for: requested)
        if !items.isEmpty { opensNext = false }
        if opens { marginDue = .greatestFiniteMagnitude }

        // The reader's row before anything moves: the first row on screen whose height is
        // settled, and how far the viewport top is into it.
        recomputeTops()
        var anchor: (index: Int, offset: CGFloat)?
        switch requested {
        case .row(let id, let offset)?:
            if let i = indexByID[id] { anchor = (i, offset) }
        case .offset, .bottom?, nil:
            break
        }
        if anchor == nil, requested == nil, let carried = carriedAnchor, let i = indexByID[carried.id] {
            anchor = (i, carried.offset)
        }
        if anchor == nil, requested == nil, !wasEmpty {
            anchor = readerAnchor(at: current)
        }
        carriedAnchor = nil
        if let collapse = pendingCollapse, Date() < collapse.until, let i = indexByID[collapse.id] {
            // Up by what folded once the row is measured below; where it went at the click until then.
            anchor = (i, collapse.interim)
        } else if let held = heldRow, Date() < held.until, let i = indexByID[held.id], requested == nil {
            anchor = (i, held.offset)
        }

        func target() -> CGFloat {
            switch requested {
            case .bottom?: return maxOffset
            case .offset(let y)?: return min(max(0, y), maxOffset)
            default:
                guard let anchor else { return min(max(0, current), max(maxOffset, current)) }
                return min(max(0, tops[anchor.index] + anchor.offset), maxOffset)
            }
        }

        let margin = marginWaits ? 0 : Self.margin
        var y = target()
        if opens {
            // Row by row from where the viewport is fixed (its end, or the row at its top) until
            // they fill it, so that none is measured to turn out off screen.
            let fixed = anchor?.index ?? tops.count - 1
            while true {
                let range = rows(from: y, to: y + viewH)
                guard let i = range.first(where: { $0 >= fixed && !isMeasured($0) }) ?? range.last(where: { !isMeasured($0) }) else { break }
                setHeight(measure(i), of: i)
                y = target()
            }
        }
        var changed = false
        for _ in 0..<24 {
            let range = rows(from: y - margin, to: y + viewH + margin)
            var measuredSome = false
            for i in range where !isMeasured(i) {
                let before = heightsUsed[i]
                let h = measure(i)
                let id = items[i].id
                if abs(h - before) > 0.25 {
                    measuredSome = true
                    if DeckScrollTrace.enabled { DeckScrollTrace.log("row \(id.suffix(24)) \(Int(before)) -> \(Int(h)) at \(Int(tops[i])) [top \(Int(current))]") }
                }
                if h > before + 0.5, !wasEmpty, requested == nil, let open = pendingOpen, open.id == id, Date() < open.until,
                   let held = heldRow, held.id == id, Date() < held.until {
                    // Opened in place: it eases to its new height from where it is.
                    pendingOpen = nil
                    startGrowth(id, from: before, to: h, picture: open.picture)
                } else if growth?.id == id {
                    // Its content changed again while it opened: it takes its height at once.
                    DeckScrollTrace.log("grow stopped: \(id.suffix(24)) measured \(Int(h)) at \(Int(before))")
                    endGrowth()
                }
                if let collapse = pendingCollapse, collapse.id == items[i].id, Date() < collapse.until {
                    let folded = collapse.height - h
                    if folded > 0.5 {
                        DeckScrollTrace.log("collapse \(collapse.id) \(collapse.height) -> \(h): reader at \(collapse.offset - folded)")
                        anchor = (i, collapse.offset - folded)
                        pendingCollapse = nil
                        heldRow = (collapse.id, collapse.offset - folded, Date().addingTimeInterval(0.6))
                    }
                }
            }
            guard measuredSome else { break }
            changed = true
            recomputeTops()
            y = target()
        }

        // The document: as tall as the rows, as wide as the column.
        let width = clip.bounds.width
        let newDocSize = NSSize(width: width, height: max(contentHeight, 1))
        if document.frame.size != newDocSize {
            document.setFrameSize(newDocSize)
            changed = true
        }

        // Rows on screen and around it in the document; the rest out of it.
        let range = rows(from: y - margin, to: y + viewH + margin)
        var placedIDs = Set<String>()
        for i in range {
            let host = host(for: i)
            // A row easing open keeps its full height (a hosting view centres content of another
            // height in it) and shows only the part reached so far.
            let growing = growth?.id == items[i].id
            let full = growing ? max(heightsUsed[i], growth?.to ?? 0) : heightsUsed[i]
            let frame = NSRect(x: leadingInset, y: tops[i], width: max(1, rowWidth), height: full)
            if host.frame != frame { host.frame = frame }
            if growing, let growth {
                placeGrowth(growth, host: host, top: tops[i], height: heightsUsed[i])
            } else {
                reveal(host, height: nil)
            }
            placedIDs.insert(items[i].id)
        }
        for (id, host) in hosts where !placedIDs.contains(id) && host.superview != nil {
            host.removeFromSuperview()
        }
        trimHosts(keeping: placedIDs)

        // The viewport: moved only for a placement asked for, a row kept in place, or rows that
        // changed; a scroll of the user's (rubber band included) is left alone otherwise.
        let moveViewport = requested != nil || changed || isPinnedToBottom && !isUserScrolling()
        if moveViewport, abs(y - current) > 0.25, !(isUserScrolling() && requested == nil && !changed) {
            clip.scroll(to: NSPoint(x: 0, y: y))
            reflectScrolledClipView(clip)
        }
        placedOffset = clip.bounds.minY
        if opens {
            let due = CACurrentMediaTime() + Self.marginDelay
            marginDue = due
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.marginDelay) { [weak self] in
                // Another conversation that opened in the meantime has a wait of its own.
                if self?.marginDue == due { self?.endMarginWait() }
            }
        }

        if let requested {
            switch requested {
            case .bottom:
                isPinnedToBottom = true
                placement = .bottom
            case .row, .offset:
                placement = nil
                isPinnedToBottom = false
            }
            onPlaced?(requested)
        }
    }

    /// Whether a conversation can open with only the rows on screen built. Where they are is exact
    /// all the same: every row on screen is measured, and the end, or the row asked for, is placed
    /// from those. An offset from the top is a guess at a place among rows that are not measured,
    /// which the margin's heights are part of.
    private static func marginCanWait(for requested: Placement?) -> Bool {
        switch requested {
        case .bottom?, .row?: return true
        case .offset?, nil: return false
        }
    }

    /// The margin's turn: it is built in the next pass.
    private func endMarginWait() {
        guard marginWaits else { return }
        marginDue = nil
        addsMargin = true
        document.needsLayout = true
    }

    private func readerAnchor(at y: CGFloat, keeping: (String) -> Bool = { _ in true }) -> (index: Int, offset: CGFloat)? {
        guard let first = rowIndex(at: y) else { return nil }
        let viewEnd = y + viewportHeight
        var i = first
        // A row measured for the first time moves the rows below it, not itself: the reader's
        // row is the first settled one on screen.
        while i < tops.count, tops[i] < viewEnd {
            if let m = measured[laidOutIDs[i]], abs(m.width - rowWidth) < 0.25, keeping(laidOutIDs[i]) { return (i, y - tops[i]) }
            i += 1
        }
        i = first
        while i < tops.count, !keeping(laidOutIDs[i]) { i += 1 }
        return i < tops.count ? (i, y - tops[i]) : nil
    }

    private func trimHosts(keeping placed: Set<String>) {
        let spare = hosts.count - placed.count
        guard spare > Self.keptRows else { return }
        let removable = hosts.keys.filter { !placed.contains($0) }.sorted { (hostUse[$0] ?? 0) < (hostUse[$1] ?? 0) }
        for id in removable.prefix(spare - Self.keptRows) {
            hosts[id]?.removeFromSuperview()
            hosts[id] = nil
            hostUse[id] = nil
        }
    }

    private func startGrowth(_ id: String, from: CGFloat, to: CGFloat, picture: Picture?) {
        if growth != nil { endGrowth() }
        // The row says where it opens; otherwise it is found once the row is laid out at its new height.
        let split = picture?.opensAt.map { min(max($0, picture!.top), picture!.bottom) }
        growth = Growth(id: id, from: from, to: to, start: CACurrentMediaTime(), duration: Self.growthDuration,
                        picture: picture, split: split)
        DeckScrollTrace.log("grow \(id.suffix(24)) \(Int(from)) -> \(Int(to))\(picture == nil ? " (no picture)" : "")")
        if window?.screen != nil {
            let link = displayLink(target: self, selector: #selector(growthTick))
            link.add(to: .main, forMode: .common)
            growthLink = link
        } else {
            let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.growthTick() }
            }
            RunLoop.main.add(timer, forMode: .common)
            growthTimer = timer
        }
    }

    @objc private func growthTick() {
        guard let current = growth else { endGrowth(); return }
        if current.isDone(at: CACurrentMediaTime()) {
            endGrowth()
            return
        }
        if current.split == nil, let picture = current.picture {
            // Laid out at its new height since the last pass: where what follows the opening
            // starts is where the old picture and the new layout stop matching, from the bottom.
            let visibleBottom = topOfRow(current.id).map { contentView.bounds.maxY - $0 } ?? picture.bottom
            growth?.split = hosts[current.id].flatMap { host in
                Self.movingStart(before: picture, after: host, delta: current.to - current.from, visibleBottom: visibleBottom)
            } ?? picture.bottom
            DeckScrollTrace.log("grow split \(Int(growth?.split ?? -1)) in \(Int(picture.top))..<\(Int(picture.bottom))")
        }
        document.needsLayout = true
    }

    /// The opening row at `height` so far: its new layout down to the opening's edge, and the old
    /// picture of what followed the opening under that edge.
    private func placeGrowth(_ growth: Growth, host: RowHost, top: CGFloat, height: CGFloat) {
        guard let picture = growth.picture else {
            // Nothing to move with it: it shows from its top down.
            reveal(host, height: height)
            return
        }
        let opened = max(0, height - growth.from)
        let overlay = growthOverlay ?? {
            let view = PictureView()
            view.imageScaling = .scaleAxesIndependently
            view.imageFrameStyle = .none
            growthOverlay = view
            return view
        }()
        let from: CGFloat
        if let split = growth.split {
            // Its new layout down to the edge; what followed the opening under it.
            reveal(host, height: split + opened)
            from = split
        } else {
            // Before the opening is found (one frame): the row as it was.
            reveal(host, height: picture.top)
            from = picture.top
        }
        let shown: (image: NSImage?, height: CGFloat)
        if let cached = growthCrop, cached.from == from {
            shown = (cached.image, cached.height)
        } else {
            shown = Self.crop(picture, from: from)
            growthCrop = (from, shown.image, shown.height)
        }
        if overlay.image !== shown.image { overlay.image = shown.image }
        let frame = NSRect(x: host.frame.minX, y: top + from + opened, width: host.frame.width, height: shown.height)
        if overlay.frame != frame { overlay.frame = frame }
        if overlay.superview !== document || overlay.isHidden { document.addSubview(overlay, positioned: .above, relativeTo: host) }
        overlay.isHidden = shown.height < 0.5
    }

    /// The picture's rows from `from` (points from the row's top) down, as an image.
    private static func crop(_ picture: Picture, from: CGFloat) -> (image: NSImage?, height: CGFloat) {
        let scale = CGFloat(picture.image.pixelsHigh) / max(1, picture.bottom - picture.top)
        let skip = Int(((max(picture.top, from) - picture.top) * scale).rounded())
        let rows = picture.image.pixelsHigh - skip
        guard rows > 0, let cg = picture.image.cgImage,
              let part = cg.cropping(to: CGRect(x: 0, y: skip, width: cg.width, height: rows)) else { return (nil, 0) }
        let size = NSSize(width: CGFloat(cg.width) / scale, height: CGFloat(rows) / scale)
        return (NSImage(cgImage: part, size: size), size.height)
    }

    /// The row's rows `top..<bottom` as drawn.
    private static func picture(of host: NSView, top: CGFloat, bottom: CGFloat) -> NSBitmapImageRep? {
        guard bottom - top >= 1 else { return nil }
        let rect = host.isFlipped
            ? NSRect(x: 0, y: top, width: host.bounds.width, height: bottom - top)
            : NSRect(x: 0, y: host.bounds.height - bottom, width: host.bounds.width, height: bottom - top)
        guard let rep = host.bitmapImageRepForCachingDisplay(in: rect) else { return nil }
        host.cacheDisplay(in: rect, to: rep)
        return rep
    }

    /// Where what follows an opening starts in the row before it opened: the old picture and the
    /// row as laid out now, `delta` lower, match from the picture's bottom up to there. Nil when
    /// they do not match at all.
    static func movingStart(before picture: Picture, after host: NSView, delta: CGFloat, visibleBottom: CGFloat) -> CGFloat? {
        let old = picture.image
        let scale = CGFloat(old.pixelsHigh) / max(1, picture.bottom - picture.top)
        let margin: CGFloat = 3
        // Only what is on screen in the new layout is drawn: the old rows compared are those that
        // are still on screen `delta` lower.
        let compareBottom = min(picture.bottom, visibleBottom - delta)
        guard compareBottom - picture.top >= 4 else { return nil }
        let skipBottom = Int(((picture.bottom - compareBottom) * scale).rounded())
        let top = max(0, picture.top + delta - margin)
        let bottom = min(host.bounds.height, compareBottom + delta + margin)
        guard let new = Self.picture(of: host, top: top, bottom: bottom),
              new.pixelsWide == old.pixelsWide, new.bitsPerPixel == old.bitsPerPixel,
              let oldData = old.bitmapData, let newData = new.bitmapData else { return nil }
        let rowBytes = old.pixelsWide * old.bitsPerPixel / 8
        func same(_ r: Int, _ q: Int) -> Bool {
            memcmp(oldData + r * old.bytesPerRow, newData + q * new.bytesPerRow, rowBytes) == 0
        }
        // Content `delta` lower sits this many pixel rows further down the new picture; frames are
        // rounded to pixels, so a few rows either way.
        let base = Int(((picture.top + delta - top) * scale).rounded())
        var best = 0
        for shift in (base - 3)...(base + 3) {
            var matched = 0
            var r = old.pixelsHigh - 1 - skipBottom
            while r >= 0, r + shift >= 0, r + shift < new.pixelsHigh, same(r, r + shift) {
                matched += 1
                r -= 1
            }
            best = max(best, matched)
        }
        guard best > 0 else { return nil }
        return picture.top + CGFloat(old.pixelsHigh - skipBottom - best) / scale
    }

    /// Shows the top `height` points of the row only (what an opening row has reached); nil: all of it.
    private func reveal(_ host: RowHost, height: CGFloat?) {
        guard let height else {
            if host.layer?.mask != nil { host.layer?.mask = nil }
            return
        }
        host.wantsLayer = true
        guard let layer = host.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let mask = layer.mask ?? CALayer()
        mask.backgroundColor = NSColor.black.cgColor
        let bounds = host.bounds
        // Layer coordinates start at the bottom unless the view is flipped.
        let y = host.isFlipped || layer.isGeometryFlipped ? 0 : bounds.height - height
        mask.frame = CGRect(x: 0, y: y, width: bounds.width, height: max(0, height))
        if layer.mask !== mask { layer.mask = mask }
        CATransaction.commit()
    }

    private func endGrowth() {
        if let id = growth?.id {
            if let host = hosts[id] { reveal(host, height: nil) }
            DeckScrollTrace.log("grown \(id.suffix(24)) [top \(Int(contentView.bounds.minY))]")
        }
        growth = nil
        growthOverlay?.removeFromSuperview()
        growthOverlay?.image = nil
        growthCrop = nil
        growthLink?.invalidate()
        growthLink = nil
        growthTimer?.invalidate()
        growthTimer = nil
        document.needsLayout = true
    }

    /// A built row was laid out: when its content no longer has the height it was placed at
    /// (it changed by itself), it is measured and placed again in this layout pass.
    fileprivate func rowLaidOut(_ id: String, height: CGFloat) {
        guard !isTiling, height.isFinite, let m = measured[id], abs(m.width - rowWidth) < 0.25,
              abs(m.height - height) > 0.25, !dirty.contains(id) else { return }
        dirty.insert(id)
        document.needsLayout = true
    }

    /// Drops every built row and measured height: the rows are built and measured afresh.
    func rebuild() {
        if growth != nil { endGrowth() }
        for host in hosts.values { host.removeFromSuperview() }
        hosts.removeAll()
        hostUse.removeAll()
        measured.removeAll()
        dirty.removeAll()
        document.needsLayout = true
    }

    // MARK: Placement

    /// Puts the viewport where `placement` says, now.
    func place(_ placement: Placement) {
        self.placement = placement
        if placement == .bottom { isPinnedToBottom = true }
        heldRow = nil
        pendingCollapse = nil
        // Now when the list is laid out; otherwise on its first pass.
        document.needsLayout = true
        document.layoutSubtreeIfNeeded()
    }

    /// The user left the end (scrolled up): rows changing no longer pull the viewport down.
    func stopFollowing() {
        isPinnedToBottom = false
        if placement == .bottom { placement = nil }
    }

    /// The user came back to the end.
    func follow() {
        isPinnedToBottom = true
        placement = .bottom
        document.needsLayout = true
    }

    /// Keeps the row where it is on screen while it changes height (see `DeckRowPlacement`).
    /// `foldTop`/`foldEnd`: where what a collapse from below hides starts and its button is, in
    /// points below the viewport top (SwiftUI's `.scrollView` space resolves to the viewport of
    /// this scroll view); when that starts above the viewport, the viewport goes up by what folds.
    func keepRowInPlace(_ id: String, collapsing: Bool, foldTop: CGFloat?, foldEnd: CGFloat?, opensAt: CGFloat? = nil) -> Bool {
        guard let i = laidOutIndex[id], i < tops.count, hosts[id]?.superview === document else { return false }
        let visibleTop = contentView.bounds.minY
        let offset = visibleTop - tops[i]
        stopFollowing()
        placement = nil
        let until = Date().addingTimeInterval(0.6)
        pendingOpen = nil
        if !collapsing, let host = hosts[id] {
            // The row as it is on screen now, for what follows the opening to move down from.
            let top = max(0, visibleTop - tops[i])
            let bottom = min(heightsUsed[i], contentView.bounds.maxY - tops[i])
            if let image = Self.picture(of: host, top: top, bottom: bottom) {
                pendingOpen = (id, Picture(image: image, top: top, bottom: bottom, opensAt: opensAt), until)
            }
        }
        if collapsing, let foldTop, let foldEnd, foldTop < 0 {
            // What folds starts above the screen: the button and what follows stay put.
            let target = offset - max(0, foldEnd - foldTop)
            pendingCollapse = (id, offset, heightsUsed[i], target, until)
            // Up now by what will fold, while the row is still built; exact once measured.
            let y = min(max(0, tops[i] + target), maxOffset)
            contentView.scroll(to: NSPoint(x: 0, y: y))
            reflectScrolledClipView(contentView)
        } else {
            heldRow = (id, offset, until)
        }
        return true
    }

    // MARK: Reading the position

    /// The row at the viewport top (or the first below it) and how far the top is into it.
    func anchorAtViewportTop() -> (id: String, offset: CGFloat)? {
        let y = contentView.bounds.minY
        guard let i = rowIndex(at: y) else { return nil }
        return (laidOutIDs[i], y - tops[i])
    }

    var offsetFromTop: CGFloat { contentView.bounds.minY }
    var distanceFromBottom: CGFloat { max(0, contentHeight - contentView.bounds.maxY) }
    var scrollableHeight: CGFloat { maxOffset }

    /// The document frame of a built row in the document, nil when it is not in it.
    func frameOfBuiltRow(_ id: String) -> NSRect? {
        guard let host = hosts[id], host.superview === document else { return nil }
        return host.frame
    }

    /// The top of a row in the document (measured or estimated rows above it).
    func topOfRow(_ id: String) -> CGFloat? {
        guard let i = laidOutIndex[id], i < tops.count else { return nil }
        return tops[i]
    }

    /// Its place among the rows laid out.
    func placeOfRow(_ id: String) -> Int? { laidOutIndex[id] }

    /// The message the row shows (part of).
    func messageOfRow(_ id: String) -> String? { indexByID[id].flatMap { items[$0].messageID } }

    /// The row is one of the list's.
    func hasRow(_ id: String) -> Bool { indexByID[id] != nil }

    /// Ids of the rows built in the document.
    var builtRowIDs: [String] {
        hosts.compactMap { $0.value.superview === document ? $0.key : nil }
    }

    var rowCount: Int { items.count }
}

/// Where a scroll wheel event over the conversation goes. Rows hold scroll views of their own: a
/// wide table or code block scrolls sideways in a SwiftUI `ScrollView(.horizontal)`, an AppKit
/// scroll view. AppKit gives a wheel event to the innermost scroll view under the pointer, and
/// SwiftUI's keeps the vertical motion too: over a table the wheel did nothing. A motion the inner
/// view cannot make (mostly vertical, for a view that scrolls only sideways) is the list's.
///
/// A trackpad gesture is routed once, when it begins (its first motion), and AppKit keeps the
/// rest of it, its momentum included, on the view that took the begin, wherever the pointer goes.
/// Its touch-down (`mayBegin`, no motion yet) over a nested scroll view is held back, so that
/// AppKit attaches the gesture where the begin goes. A mouse wheel, without phases, event by event.
struct DeckNestedScrollRouting {
    enum Decision: Equatable {
        /// Where AppKit delivers it (the view under the pointer, or the one the gesture is on).
        case asDelivered
        /// To the conversation's list.
        case list
        /// Nowhere: a touch-down over a nested scroll view, before the gesture shows its way.
        case held
    }

    /// What the scroll view nested in a row under the pointer can scroll.
    struct Inner: Equatable {
        var scrollsHorizontally: Bool
        var scrollsVertically: Bool
    }

    private var gestureRoute: Decision?

    /// The way of a motion of `dx`, `dy` over `inner` (nil: no nested scroll view there).
    static func route(dx: CGFloat, dy: CGFloat, over inner: Inner?) -> Decision {
        guard let inner else { return .asDelivered }
        let innerTakes = abs(dx) > abs(dy) ? inner.scrollsHorizontally : (inner.scrollsVertically && dy != 0)
        return innerTakes ? .asDelivered : .list
    }

    /// The way of one event. `inner` is asked only when the event starts something: a gesture
    /// (touch-down or begin) or a wheel click.
    mutating func route(phase: NSEvent.Phase, momentumPhase: NSEvent.Phase, dx: CGFloat, dy: CGFloat,
                        inner: () -> Inner?) -> Decision {
        if phase.isEmpty && momentumPhase.isEmpty {
            return Self.route(dx: dx, dy: dy, over: inner())
        }
        if phase.contains(.mayBegin) {
            gestureRoute = inner() == nil ? .asDelivered : .held
            return gestureRoute!
        }
        if phase.contains(.began) {
            gestureRoute = Self.route(dx: dx, dy: dy, over: inner())
            return gestureRoute!
        }
        let route = gestureRoute ?? .asDelivered
        // Touch-down and lift without moving: the lift goes where the touch-down went.
        if phase.contains(.cancelled) || phase.contains(.ended), route == .held { gestureRoute = nil }
        return route
    }
}

/// The list in SwiftUI.
struct DeckConversationList: NSViewRepresentable {
    let items: [DeckConversationListView.Item]
    let rowWidth: CGFloat
    let selection: DeckMessageSelection
    let imageContext: DeckImageContext
    let onMake: (DeckConversationListView) -> Void

    func makeNSView(context: Context) -> DeckConversationListView {
        let view = DeckConversationListView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        Self.connect(selection, to: view)
        onMake(view)
        return view
    }

    /// The selection's texts report frames in their rows; the list places the rows. A row away
    /// from the screen is not built: its texts keep a place (where the row would be) for a
    /// selection that runs through it, and take no clicks.
    private static func connect(_ selection: DeckMessageSelection, to view: DeckConversationListView) {
        view.selectionHost.selection = selection
        selection.rowOrigin = { [weak view] row in
            guard let view else { return nil }
            if let frame = view.frameOfBuiltRow(row) { return frame.origin }
            return view.topOfRow(row).map { CGPoint(x: view.leadingInset, y: $0) }
        }
        selection.rowIsBuilt = { [weak view] row in view?.frameOfBuiltRow(row) != nil }
        selection.rowOrder = { [weak view] row in view?.placeOfRow(row) }
        selection.rowMessage = { [weak view] row in view?.messageOfRow(row) }
    }

    func updateNSView(_ view: DeckConversationListView, context: Context) {
        let env = context.environment
        let imageContext = imageContext
        view.decorate = { content, _ in
            AnyView(
                content
                    .coordinateSpace(.named(DeckMessageSelection.coordinateSpace))
                    .environment(\.deckImageContext, imageContext)
                    .environment(\.openURL, env.openURL)
                    .environment(\.deckOpenSubagent, env.deckOpenSubagent)
                    .environment(\.deckSubagentLogs, env.deckSubagentLogs)
                    .environment(\.colorScheme, env.colorScheme)
            )
        }
        if view.selectionHost.selection !== selection { Self.connect(selection, to: view) }
        view.rowWidth = rowWidth
        view.setItems(items)
    }

    static func dismantleNSView(_ view: DeckConversationListView, coordinator: ()) {
        view.selectionHost.stopMonitoring()
    }
}
