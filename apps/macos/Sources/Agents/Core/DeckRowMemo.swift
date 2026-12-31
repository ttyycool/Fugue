import Foundation

/// What the store derives from one listed tab for its row: whether an agent runs in it (and
/// which terminal), its split into one entry per agent pane, the terminal whose server activity
/// the row shows, and the row's key.
///
/// Deriving these reads each terminal's agent (`detectedAgentName`: the program, its title, its
/// statuses), which the store did for every tab of a host on every refresh, after any change to
/// any of them (1-2 MB allocated per change with 40 tabs). `DeckRowMemo` keeps them per tab and
/// derives them again only for a tab whose listing changed: the same tab value gives the same
/// row, so the result is the one a derivation of every tab gives.
struct DeckTabRow {
    let window: DeckWindowSnapshot
    /// `window.hasActiveAgent`
    let hasActiveAgent: Bool
    /// `window.splitIntoAgentPanes()`
    let panes: [DeckWindowSnapshot]
    /// `window.activityBlock?.block_id`
    let activityBlockID: String?
    /// The index in `window.blocks` of `window.activeAgentBlock ?? window.focusedBlock`.
    let agentOrFocusedIndex: Int?
    /// The terminals running Codex or TRAE (their thread ids are looked up).
    let codexBlocks: [DeckBlockSnapshot]
    /// `DeckStore.threadKey` for the window's own session, made when first asked for.
    var key: String?

    init(_ window: DeckWindowSnapshot) {
        self.window = window
        hasActiveAgent = window.hasActiveAgent
        panes = window.splitIntoAgentPanes()
        activityBlockID = window.activityBlock?.block_id
        if let block = window.activeAgentBlock ?? window.focusedBlock {
            agentOrFocusedIndex = window.blocks.firstIndex { $0.block_id == block.block_id && $0 == block }
        } else {
            agentOrFocusedIndex = nil
        }
        codexBlocks = window.blocks.filter { block in
            guard let agent = block.detectedAgentName else { return false }
            return agent == "Codex" || agent == "TRAE"
        }
    }

    var agentOrFocusedBlock: DeckBlockSnapshot? { agentOrFocusedIndex.map { window.blocks[$0] } }
}

/// The rows derived so far, per host and tab (window id); see `DeckTabRow`. Main thread only.
final class DeckRowMemo {
    private struct Key: Hashable {
        var host: String
        var window: String
    }

    private struct Entry {
        var row: DeckTabRow
        var pass: UInt64
        /// The tab's activity row (`indexServerActivityRows`) for these features, once made.
        var activityRow: (features: [String]?, row: DeckServerActivityRow?)?
    }

    /// One flat dictionary: a nested one was copied whole on each write in place.
    private var tabs: [Key: Entry] = [:]
    private var pass: UInt64 = 0
    /// Rows derived and rows reused (tests and measurements).
    private(set) var derived = 0
    private(set) var reused = 0
    /// Off: every row is derived again, as before (a test's reference).
    var isOn = true

    /// Starts a refresh of a host: `sweep` then forgets the tabs it did not see.
    func beginPass() -> UInt64 {
        pass &+= 1
        return pass
    }

    /// The row of `window` on `host`: kept while the tab is unchanged, else derived again.
    func row(_ window: DeckWindowSnapshot, host: String) -> DeckTabRow {
        guard isOn else {
            derived += 1
            return DeckTabRow(window)
        }
        let key = Key(host: host, window: window.window_id)
        if let entry = tabs[key], Self.same(entry.row.window, window) {
            if entry.pass != pass { tabs[key]?.pass = pass }
            reused += 1
            return entry.row
        }
        derived += 1
        let row = DeckTabRow(window)
        tabs[key] = Entry(row: row, pass: pass)
        return row
    }

    /// The row of `window` and its key in session `sessionID` (`DeckStore.threadKey`), the key
    /// made once per tab.
    func keyed(_ window: DeckWindowSnapshot, host: String, sessionID: String) -> (row: DeckTabRow, key: String) {
        let row = row(window, host: host)
        guard isOn, window.session_id == sessionID else {
            return (row, DeckStore.threadKey(hostID: host, sessionID: sessionID, windowID: window.window_id))
        }
        if let key = row.key { return (row, key) }
        let key = DeckStore.threadKey(hostID: host, sessionID: sessionID, windowID: window.window_id)
        tabs[Key(host: host, window: window.window_id)]?.row.key = key
        return (row, key)
    }

    /// The activity row `make` gives for this tab and these features, made once while the tab
    /// and the features are unchanged (call after `row`/`keyed` for the same tab).
    func activityRow(_ window: DeckWindowSnapshot, host: String, features: [String]?,
                     make: () -> DeckServerActivityRow?) -> DeckServerActivityRow? {
        guard isOn else { return make() }
        let key = Key(host: host, window: window.window_id)
        if let entry = tabs[key], Self.same(entry.row.window, window), let cached = entry.activityRow, cached.features == features {
            return cached.row
        }
        let made = make()
        if tabs[key] != nil, let entry = tabs[key], Self.same(entry.row.window, window) {
            tabs[key]?.activityRow = (features, made)
        }
        return made
    }

    /// `a == b`, cheaply when both hold the same storage of terminals: the memo keeps a reference
    /// to it, so it cannot have been changed in place, and the same storage holds the same
    /// terminals. Only the tab's own fields are compared then (all of them: see
    /// `DeckRowMemoTests.testTheCheapTabComparisonCoversEveryField`).
    static func same(_ a: DeckWindowSnapshot, _ b: DeckWindowSnapshot) -> Bool {
        let shared = a.blocks.withUnsafeBufferPointer { x in b.blocks.withUnsafeBufferPointer { y in x.baseAddress == y.baseAddress && x.count == y.count } }
        guard shared else { return a == b }
        return a.window_id == b.window_id && a.session_id == b.session_id && a.label == b.label
            && a.focused_block_id == b.focused_block_id && a.fugue_window_id == b.fugue_window_id && a.muted == b.muted
            && a.web_shell == b.web_shell && a.activity == b.activity
    }

    /// Forgets the tabs of `host` not seen since `since` (closed tabs).
    func sweep(host: String, since: UInt64) {
        guard tabs.contains(where: { $0.key.host == host && $0.value.pass < since }) else { return }
        tabs = tabs.filter { $0.key.host != host || $0.value.pass >= since }
    }

    func forget(host: String) { tabs = tabs.filter { $0.key.host != host } }
}
