import AppKit
import SwiftUI
import CTerminal

enum TerminalFindGeometry {
    static let height: CGFloat = 34
    static let outerInset: CGFloat = 8
    static let bottomClearance = height + outerInset * 2
}

struct TerminalFindBar: NSViewRepresentable {
    let pane: TerminalPane
    let dark: Bool
    @Environment(\.workspaceTheme) private var selectedTheme
    @Environment(\.workspaceInterface) private var interfaceAppearance

    func makeNSView(context: Context) -> TerminalFindView { TerminalFindView(pane: pane, dark: dark) }
    func updateNSView(_ view: TerminalFindView, context: Context) { view.dark = dark; view.selectedTheme = selectedTheme; view.interfaceAppearance = interfaceAppearance; view.refresh() }
}

final class TerminalFindView: NSView, NSTextFieldDelegate {
    let pane: TerminalPane
    let field = QueryTextField()
    private let count = NSTextField(labelWithString: "")
    private let older = NSButton()
    private let newer = NSButton()
    private let close = NSButton()
    var dark: Bool
    var selectedTheme: WorkspaceTheme?
    var interfaceAppearance = WorkspaceInterfaceAppearance.standard
    var presentationEligible: Bool { !pane.isClosed && (pane.view?.presentationEligible ?? true) && pane.searchOpen && pane.searchBar === self }
    override func hitTest(_ point: NSPoint) -> NSView? { presentationEligible ? super.hitTest(point) : nil }
    override func isAccessibilityHidden() -> Bool { !presentationEligible || super.isAccessibilityHidden() }

    init(pane: TerminalPane, dark: Bool) {
        self.pane = pane
        self.dark = dark
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Find in Scrollback")
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 12)
        field.cell?.wraps = false; field.cell?.isScrollable = true
        field.maximumNumberOfLines = 1
        field.placeholderString = "Find in Scrollback"
        field.setAccessibilityLabel("Find")
        field.setAccessibilityIdentifier("terminal-search")
        field.delegate = self
        field.presentationEligible = { [weak self] in self?.presentationEligible == true }
        count.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        count.alignment = .right
        count.lineBreakMode = .byTruncatingHead
        count.setAccessibilityIdentifier("terminal-search-count")
        for (button, symbol, label, action) in [
            (newer, "chevron.up", "Find Previous", #selector(findNewer)),
            (older, "chevron.down", "Find Next", #selector(findOlder)),
            (close, "xmark", "Done", #selector(closeFind))
        ] {
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
            button.imagePosition = .imageOnly
            button.isBordered = false
            button.target = self
            button.action = action
            button.toolTip = label
            button.setAccessibilityLabel(label)
            addSubview(button)
        }
        addSubview(field)
        addSubview(count)
        pane.searchBar = self
        refresh()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unsupported") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            pane.searchBar = self
            pane.onViewReady?()
        } else if pane.searchBar === self { pane.searchBar = nil }
    }

    func refresh() {
        isHidden = !pane.searchOpen
        guard pane.searchOpen else { return }
        let theme = TerminalTheme(dark: dark, theme: selectedTheme, interface: interfaceAppearance).colors
        layer?.backgroundColor = NSColor(rgb: theme.chrome).cgColor
        layer?.borderColor = NSColor(rgb: theme.border).cgColor
        field.textColor = NSColor(rgb: theme.foreground)
        if (field.currentEditor() as? NSTextView)?.hasMarkedText() != true, field.stringValue != pane.searchQuery {
            field.stringValue = pane.searchQuery
        }
        let state = pane.searchState
        let historyTotal = pane.totalHistoryMatches
        let combinedTotal = state.total + historyTotal
        if state.failed { count.stringValue = "Unavailable" }
        else if state.busy { count.stringValue = "Searching" }
        else if pane.searchQuery.isEmpty { count.stringValue = "" }
        else if combinedTotal == 0 { count.stringValue = "No matches" }
        else if let histIdx = pane.selectedHistoryMatchIndex, historyTotal > 0 {
            count.stringValue = L(format: "History %d of %d", histIdx + 1, historyTotal)
        }
        else if let selected = state.selected {
            if historyTotal > 0 {
                count.stringValue = "\(selected + 1)/\(state.total) · +\(historyTotal)"
            } else {
                count.stringValue = "Match \(selected + 1) of \(state.total)"
            }
        }
        else if historyTotal > 0 {
            count.stringValue = L(format: "%d in history", historyTotal)
        }
        else { count.stringValue = "\(state.total) matches" }
        field.setAccessibilityHelp(count.stringValue)
        count.textColor = NSColor(rgb: combinedTotal == 0 && !pane.searchQuery.isEmpty && !state.busy ? 0xb06a59 : theme.secondary)
        older.isEnabled = !state.busy && !state.failed && combinedTotal > 0
        // Gate the initial Previous button, while its keyboard shortcut
        // remains available to wrap. The gate lasts only until user navigation.
        newer.isEnabled = older.isEnabled && pane.hasNavigatedSearch
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let size: CGFloat = 22
        let closeX = bounds.width - size - 5
        close.frame = NSRect(x: closeX, y: 6, width: size, height: size)
        older.frame = NSRect(x: closeX - size, y: 6, width: size, height: size)
        newer.frame = NSRect(x: closeX - size * 2, y: 6, width: size, height: size)
        let showCount = bounds.width >= 300
        count.isHidden = !showCount
        let countWidth: CGFloat = showCount ? 108 : 0
        count.frame = NSRect(x: newer.frame.minX - countWidth - 6, y: 10, width: countWidth, height: 14)
        field.frame = NSRect(x: 10, y: 8, width: max(0, newer.frame.minX - countWidth - 20), height: 18)
    }

    func clearQueryInput() {
        if let editor = field.currentEditor() as? NSTextView {
            let hadMarked = editor.hasMarkedText()
            editor.unmarkText()
            if hadMarked { editor.inputContext?.discardMarkedText() }
            editor.string = ""
            editor.setSelectedRange(NSRange(location: 0, length: 0))
        }
        field.stringValue = ""
    }
    func controlTextDidBeginEditing(_ notification: Notification) {
        guard presentationEligible else { return }
        pane.onFocus?()
    }
    func controlTextDidChange(_ notification: Notification) {
        guard presentationEligible,
              (field.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
        pane.updateSearchQuery(field.stringValue)
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard presentationEligible else { return false }
        switch NSStringFromSelector(commandSelector) {
        case "insertNewline:": pane.moveSearch(older: NSApp.currentEvent?.modifierFlags.contains(.shift) != true)
        case "insertNewlineIgnoringFieldEditor:": pane.moveSearch(older: false)
        case "cancelOperation:": pane.closeSearch()
        default: return false
        }
        return true
    }
    private func navigate(older: Bool) {
        guard window != nil, presentationEligible else { return }
        pane.onFocus?()
        pane.focusSearch(selectAll: false)
        pane.moveSearch(older: older)
    }
    @objc private func findOlder() { navigate(older: true) }
    @objc private func findNewer() { navigate(older: false) }
    @objc private func closeFind() { if presentationEligible { pane.closeSearch() } }
}

/// Floating history match dropdown anchored directly below `TerminalFindBar` when searching
/// inside an Alternate Screen TUI (Claude Code, Codex, TRAE, vim, less, tmux)
/// or resumed coding-agent transcript whose older text is not in VT scrollback.
struct TerminalHistorySearchPanel: View {
    @ObservedObject var pane: TerminalPane
    let dark: Bool
    @Environment(\.workspaceTheme) private var selectedTheme
    @Environment(\.workspaceInterface) private var interfaceAppearance
    @State private var collapsed = false
    @State private var copiedMatchID: Int?

    private var theme: TerminalTheme {
        TerminalTheme(dark: dark, theme: selectedTheme, interface: interfaceAppearance)
    }

    var body: some View {
        let matches = pane.historyMatches
        let query = pane.searchQuery
        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack(spacing: 6) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(theme.secondary)
                Text(L(format: "History Matches (%d)", pane.totalHistoryMatches))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(theme.foreground)
                if let firstSource = matches.first?.source {
                    Text(firstSource.badgeTitle)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(theme.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(theme.foreground.opacity(0.08), in: Capsule())
                }
                Spacer(minLength: 4)
                if pane.searchInAlternateScreen {
                    Button {
                        pane.scrollAltScreen(up: true, ticks: 8)
                    } label: {
                        Image(systemName: "arrow.up.to.line")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(theme.secondary)
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(.plain)
                    .help(L("Scroll terminal up to browse history"))
                    .accessibilityLabel(L("Scroll terminal up to browse history"))
                }
                Button {
                    collapsed.toggle()
                } label: {
                    Image(systemName: collapsed ? "chevron.down" : "chevron.up")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(theme.secondary)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(collapsed ? L("Expand History Matches") : L("Collapse History Matches"))
            }
            .padding(.horizontal, 10)
            .frame(height: 28)

            if !collapsed {
                Divider().opacity(0.5)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(matches.enumerated()), id: \.element.id) { idx, match in
                                let selected = pane.selectedHistoryMatchIndex == idx
                                historyRow(match, index: idx, query: query, selected: selected)
                                    .id(match.id)
                            }
                        }
                        .padding(5)
                    }
                    .frame(maxHeight: 240)
                    .fixedSize(horizontal: false, vertical: true)
                    .onChange(of: pane.selectedHistoryMatchIndex) { _, newIdx in
                        if let newIdx, matches.indices.contains(newIdx) {
                            withAnimation(.easeOut(duration: 0.12)) {
                                proxy.scrollTo(matches[newIdx].id, anchor: .center)
                            }
                        }
                    }
                }
            }
        }
        .background(Color(nsColor: NSColor(rgb: theme.colors.chrome)), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color(nsColor: NSColor(rgb: theme.colors.border)), lineWidth: 1)
        )
        .shadow(color: .black.opacity(dark ? 0.35 : 0.14), radius: 12, y: 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("terminal-search-history-panel")
    }

    private func historyRow(_ match: TerminalHistoryMatch, index: Int, query: String, selected: Bool) -> some View {
        let fg = selected ? theme.accentOnSolid : theme.foreground
        let subFg = selected ? theme.accentOnSolid.opacity(0.78) : theme.secondary
        let isCopied = copiedMatchID == match.id
        return HStack(alignment: .top, spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                if selected, let before = match.contextBefore, !before.isEmpty {
                    Text(before)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(subFg)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Text(highlightedSnippet(match.text, query: query, selected: selected))
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(fg)
                    .lineLimit(selected ? 4 : 2)
                    .truncationMode(.middle)
                if selected, let after = match.contextAfter, !after.isEmpty {
                    Text(after)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(subFg)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                let block = [match.contextBefore, match.text, match.contextAfter]
                    .compactMap { $0 }
                    .filter { !$0.isEmpty }
                    .joined(separator: "\n")
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(selected ? block : match.text, forType: .string)
                copiedMatchID = match.id
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    if copiedMatchID == match.id { copiedMatchID = nil }
                }
            } label: {
                Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(isCopied ? (selected ? theme.accentOnSolid : Color.green) : subFg)
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .help(L("Copy matched text"))
            .accessibilityLabel(L("Copy matched text"))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .contentShape(Rectangle())
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(selected ? theme.accentSolid : Color.clear)
        )
        .onTapGesture {
            pane.selectHistoryMatch(at: index)
            pane.focusSearch(selectAll: false)
        }
        .accessibilityIdentifier("terminal-search-history-row-\(index)")
    }

    private func highlightedSnippet(_ text: String, query: String, selected: Bool) -> AttributedString {
        // Center snippet around first match when line is very long so the match is always visible.
        let display: String
        if text.count > 160,
           let range = text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) {
            let startOffset = max(0, text.distance(from: text.startIndex, to: range.lowerBound) - 36)
            let startIdx = text.index(text.startIndex, offsetBy: startOffset)
            let endOffset = min(text.count, startOffset + 160)
            let endIdx = text.index(text.startIndex, offsetBy: endOffset)
            let prefix = startOffset > 0 ? "…" : ""
            let suffix = endOffset < text.count ? "…" : ""
            display = prefix + String(text[startIdx..<endIdx]) + suffix
        } else {
            display = text
        }

        var attributed = AttributedString(display)
        guard !query.isEmpty else { return attributed }
        let highlightBg = selected
            ? Color.white.opacity(0.26)
            : Color(nsColor: NSColor(rgb: dark ? 0x805d39 : 0xe7b471)).opacity(0.75)
        var searchStart = display.startIndex
        while searchStart < display.endIndex,
              let range = display.range(of: query, options: [.caseInsensitive], range: searchStart..<display.endIndex) {
            if let attrRange = Range(range, in: attributed) {
                attributed[attrRange].backgroundColor = highlightBg
                attributed[attrRange].font = .system(size: 11.5, weight: .semibold, design: .monospaced)
            }
            searchStart = range.upperBound
        }
        return attributed
    }
}
