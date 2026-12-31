import AppKit
import CTerminal
import FugueFoundation
import os
import FugueControlProtocol

enum PathBrowserPurpose { case insertPath, goToDirectory }

struct PathCandidate: Equatable {
    let path: String
    let input: String
    let name: String
    let directory: Bool
    var recent = false
}

enum LocalPathCatalog {
    static let recentKey = "recentInsertPaths"
    static func valid(_ path: String) -> Bool {
        !path.isEmpty && !path.unicodeScalars.contains { $0.value < 32 || (127...159).contains($0.value) }
    }
    static func escaped(_ path: String) -> String? {
        guard valid(path) else { return nil }
        let metacharacters = CharacterSet(charactersIn: " \\\"'`$&;|<>()[]{}*!?#^~")
        return path.unicodeScalars.enumerated().map { index, scalar in
            let homePrefix = index == 0 && scalar == "~" && (path == "~" || path.hasPrefix("~/"))
            return metacharacters.contains(scalar) && !homePrefix ? "\\" + String(scalar) : String(scalar)
        }.joined()
    }
    static var homeAliasResolutionCountForTesting: Int {
        FuguePaths.homeAliasResolutionCountForTesting
    }

    static func resetHomeAliasCacheForTesting() {
        FuguePaths.resetHomeAliasCacheForTesting()
    }

    static func abbreviated(_ path: String, home: String) -> String {
        FuguePaths.abbreviatedPath(path, home: home)
    }

    static func abbreviated(_ path: String, remoteHomes: [String]) -> String {
        guard !path.isEmpty, !remoteHomes.isEmpty else { return path }
        let usesBackslash = path.contains("\\") && !path.contains("/")
        let isWindowsPath: (String) -> Bool = { s in
            let chars = Array(s.unicodeScalars)
            return chars.count >= 2 && CharacterSet.letters.contains(chars[0]) && chars[1] == ":"
        }
        func trimTrailingSlashes(_ s: String) -> String {
            var res = s.replacingOccurrences(of: "\\", with: "/")
            while res.count > 1 && res.hasSuffix("/") {
                if res.count == 3 && isWindowsPath(res) { break }
                res.removeLast()
            }
            return res
        }

        let normPath = trimTrailingSlashes(path)
        let windowsStyle = isWindowsPath(normPath)
        let sortedHomes = remoteHomes
            .map(trimTrailingSlashes)
            .filter { home in
                !home.isEmpty && home != "/" && !(home.count == 3 && home.hasSuffix(":/") && isWindowsPath(home))
            }
            .sorted { $0.count > $1.count }

        for normHome in sortedHomes {
            let caseInsensitive = windowsStyle || isWindowsPath(normHome)
            let options: String.CompareOptions = caseInsensitive ? [.caseInsensitive] : []
            if normPath.compare(normHome, options: options) == .orderedSame {
                return "~"
            }
            let slashHome = normHome + "/"
            let matchOptions: String.CompareOptions = caseInsensitive ? [.anchored, .caseInsensitive] : [.anchored]
            if normPath.count > slashHome.count,
               let range = normPath.range(of: slashHome, options: matchOptions) {
                let tail = String(normPath[range.upperBound...])
                if usesBackslash {
                    return "~\\" + tail.replacingOccurrences(of: "/", with: "\\")
                }
                return "~/" + tail
            }
        }
        return path
    }
    static func recentPaths(_ defaults: UserDefaults) -> [String] {
        var seen = Set<String>()
        return Array((defaults.stringArray(forKey: recentKey) ?? []).filter {
            $0.hasPrefix("/") && valid($0) && seen.insert($0).inserted
        }.prefix(20))
    }
    static func remember(_ path: String, defaults: UserDefaults) {
        guard path.hasPrefix("/"), valid(path) else { return }
        defaults.set(Array(([path] + recentPaths(defaults).filter { $0 != path }).prefix(20)), forKey: recentKey)
    }
    static func removeRecent(_ path: String, defaults: UserDefaults) {
        defaults.set(recentPaths(defaults).filter { $0 != path }, forKey: recentKey)
    }
    static let defaultMaxEntries = 500
    static func entries(query: String, base: String, home: String, recents: [String],
                        files: FileManager = .default,
                        directoriesOnly: Bool = false,
                        maxResults: Int = defaultMaxEntries,
                        isCancelled: (() -> Bool)? = nil) -> [PathCandidate] {
        guard valid(base), query.isEmpty || valid(query) else { return [] }
        if isCancelled?() == true { return [] }
        let useHome = !query.hasPrefix("/")
        func resolve(_ input: String) -> String {
            let expanded = input == "~" ? home : input.hasPrefix("~/") ? home + input.dropFirst() : input
            let absolute = expanded.hasPrefix("/") ? expanded : base + "/" + expanded
            return (absolute as NSString).standardizingPath
        }
        func makeCandidate(_ path: String, isDirectory: Bool, name: String? = nil, recent: Bool = false) -> PathCandidate {
            let abbreviate = !recent && useHome
            let input = (abbreviate ? abbreviated(path, home: home) : path) + (isDirectory && path != "/" ? "/" : "")
            return PathCandidate(path: path, input: input, name: name ?? (path as NSString).lastPathComponent,
                                 directory: isDirectory, recent: recent)
        }
        func candidate(_ path: String, name: String? = nil, recent: Bool = false) -> PathCandidate? {
            var directory: ObjCBool = false
            guard valid(path), files.fileExists(atPath: path, isDirectory: &directory) else { return nil }
            if directoriesOnly && !directory.boolValue { return nil }
            return makeCandidate(path, isDirectory: directory.boolValue, name: name, recent: recent)
        }
        if query == "~" { return candidate(home).map { [$0] } ?? [] }
        let slash = query.lastIndex(of: "/")
        let directoryInput = slash.map { String(query[...$0]) } ?? ""
        let prefix = slash.map { String(query[query.index(after: $0)...]) } ?? query
        let directory = query.isEmpty ? base : resolve(directoryInput)
        var result: [PathCandidate] = []
        if query.isEmpty {
            result = recents.compactMap { candidate($0, name: abbreviated($0, home: home), recent: true) }
        } else if prefix.isEmpty, let current = candidate(directory) { result.append(current) }
        if isCancelled?() == true { return [] }
        let known = Set(result.map(\.path))
        // Prefetch `.isDirectoryKey` / `.isSymbolicLinkKey` in bulk via `getattrlistbulk`
        // to eliminate N separate `stat()` syscalls while keeping user symlink path spelling.
        // Resolve symlinks on the directory URL passed to `contentsOfDirectory(at:)` so
        // symlinked directory aliases enumerate their targets, while building child paths from `directory`.
        let dirURL = URL(fileURLWithPath: directory, isDirectory: true).resolvingSymlinksInPath()
        let urls = (try? files.contentsOfDirectory(
            at: dirURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        )) ?? []
        let lowerPrefix = prefix.lowercased()
        let showHidden = prefix.hasPrefix(".")
        var filtered: [(name: String, path: String, url: URL)] = []
        filtered.reserveCapacity(min(urls.count, max(16, maxResults)))
        for (idx, url) in urls.enumerated() {
            if (idx & 63) == 0, isCancelled?() == true { return [] }
            let name = url.lastPathComponent
            guard valid(name), (!name.hasPrefix(".") || showHidden) else { continue }
            if !prefix.isEmpty, !name.lowercased().hasPrefix(lowerPrefix) { continue }
            let path = directory == "/" ? "/" + name : directory + "/" + name
            guard !known.contains(path) else { continue }
            filtered.append((name, path, url))
        }
        if isCancelled?() == true { return [] }
        filtered.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let cap = max(result.count, maxResults)
        for (idx, item) in filtered.enumerated() {
            if result.count >= cap { break }
            if (idx & 63) == 0, isCancelled?() == true { return [] }
            let values = try? item.url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            let isDirectory: Bool
            if values?.isSymbolicLink == true || values?.isDirectory == nil {
                // Symlinks require stat() to determine whether target exists and is a directory.
                var dirFlag: ObjCBool = false
                guard files.fileExists(atPath: item.path, isDirectory: &dirFlag) else { continue }
                isDirectory = dirFlag.boolValue
            } else {
                isDirectory = values?.isDirectory ?? false
            }
            if directoriesOnly && !isDirectory { continue }
            result.append(makeCandidate(item.path, isDirectory: isDirectory, name: item.name))
        }
        return result
    }
}

private final class PathBrowserPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private final class PassThroughGhostLabel: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class PathQueryTextField: QueryTextField {
    var onGhostChange: ((String) -> Void)?
    var ghostSuffix: String = "" {
        didSet {
            if ghostSuffix != oldValue {
                onGhostChange?(ghostSuffix)
                needsDisplay = true
            }
        }
    }
    var ghostColor: NSColor = .tertiaryLabelColor
}

final class TerminalPathBrowser: NSObject, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    let purpose: PathBrowserPurpose
    let paneID: UUID
    let tabID: UUID
    let field = PathQueryTextField()
    let table = NSTableView()
    private(set) var entries: [PathCandidate] = []
    private(set) var loading = false
    private(set) var isOpen = false
    private(set) var panel: NSPanel
    var onInsert: (String) -> Bool = { _ in false }
    var onDismiss: (Bool) -> Void = { _ in }
    private let colors: WorkspaceThemeRoles
    private let directory: String
    private let home: String
    private let defaults: UserDefaults
    private(set) var showsRecentPaths: Bool
    private let empty = NSTextField(labelWithString: "")
    private let ghostLabel = PassThroughGhostLabel(labelWithString: "")
    private let hintLabel = NSTextField(labelWithString: "")
    private let scroll = NSScrollView()
    static var inputDebounceInterval: TimeInterval = 0.035
    private let queue = DispatchQueue(label: "local.fugue.path-catalog", qos: .userInitiated)
    private let activeGeneration = OSAllocatedUnfairLock(initialState: 0)
    private var generation = 0
    private var reloadDebounceWorkItem: DispatchWorkItem?
    private var observers: [NSObjectProtocol] = []
    private var clickMonitor: Any?

    static func inlineCompletionSuffix(query: String, candidate: PathCandidate?) -> String {
        guard !query.isEmpty, let candidate else { return "" }
        let input = candidate.input
        if input.count > query.count, input.lowercased().hasPrefix(query.lowercased()) {
            return String(input.dropFirst(query.count))
        }
        if !query.contains("/") {
            let leaf = candidate.name + (candidate.directory ? "/" : "")
            if leaf.count > query.count, leaf.lowercased().hasPrefix(query.lowercased()) {
                return String(leaf.dropFirst(query.count))
            }
        }
        return ""
    }

    var inlineCompletionSuffix: String { field.ghostSuffix }

    private func refreshInlineCompletion() {
        if (field.currentEditor() as? NSTextView)?.hasMarkedText() == true {
            field.ghostSuffix = ""
        } else {
            field.ghostSuffix = Self.inlineCompletionSuffix(query: field.stringValue, candidate: selected)
        }
        layoutGhostLabel()
    }

    private func layoutGhostLabel() {
        let suffix = field.ghostSuffix
        guard !suffix.isEmpty, !field.stringValue.isEmpty else {
            ghostLabel.stringValue = ""
            ghostLabel.isHidden = true
            return
        }
        if let editor = field.currentEditor() as? NSTextView {
            let sel = editor.selectedRange()
            if editor.hasMarkedText() || sel.length != 0 || sel.location != (field.stringValue as NSString).length {
                ghostLabel.stringValue = ""
                ghostLabel.isHidden = true
                return
            }
        }
        let textFont = field.font ?? .systemFont(ofSize: 13)
        let prefixWidth = (field.stringValue as NSString).size(withAttributes: [.font: textFont]).width
        let x = field.frame.minX + 2 + prefixWidth
        guard x < field.frame.maxX - 8 else {
            ghostLabel.stringValue = ""
            ghostLabel.isHidden = true
            return
        }
        ghostLabel.font = textFont
        ghostLabel.textColor = field.ghostColor
        ghostLabel.stringValue = suffix
        ghostLabel.frame = NSRect(x: x, y: field.frame.minY, width: field.frame.maxX - x, height: field.frame.height)
        ghostLabel.isHidden = false
    }

    init(paneID: UUID, tabID: UUID, directory: String, home: String = FugueStateDirectory.effectiveHomeDirectoryURL().path,
         defaults: UserDefaults, dark: Bool, theme: WorkspaceTheme? = nil, interface: WorkspaceInterfaceAppearance = .standard, purpose: PathBrowserPurpose = .insertPath, showsRecentPaths: Bool = true) {
        colors = TerminalTheme(dark: dark, theme: theme, interface: interface).colors
        self.purpose = purpose
        self.showsRecentPaths = showsRecentPaths
        self.paneID = paneID; self.tabID = tabID; self.directory = directory; self.home = home; self.defaults = defaults
        panel = PathBrowserPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 330),
            styleMask: [.borderless], backing: .buffered, defer: false)
        super.init()
        panel.isReleasedWhenClosed = false
        panel.hasShadow = true
        panel.backgroundColor = .clear; panel.isOpaque = false
        panel.title = purpose == .insertPath ? "Insert Path" : "Go to Directory"
        panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 330))
        root.wantsLayer = true
        let theme = colors
        root.layer?.backgroundColor = NSColor(rgb: theme.chrome).cgColor
        root.layer?.cornerRadius = 10; root.layer?.borderWidth = 1
        root.layer?.borderColor = NSColor(rgb: theme.border).cgColor
        panel.contentView = root
        field.frame = NSRect(x: 12, y: 296, width: 336, height: 22)
        field.font = .systemFont(ofSize: 13)
        field.textColor = NSColor(rgb: theme.foreground)
        field.ghostColor = NSColor(rgb: theme.tertiary)
        field.cell?.wraps = false; field.cell?.isScrollable = true
        field.maximumNumberOfLines = 1
        field.isBordered = false; field.drawsBackground = false; field.focusRingType = .none
        field.placeholderString = LocalPathCatalog.abbreviated(directory, home: home) + (directory == "/" ? "" : "/")
        if purpose == .goToDirectory { field.stringValue = directory + (directory == "/" ? "" : "/") }
        field.setAccessibilityLabel(purpose == .insertPath ? "Path" : "Directory")
        field.delegate = self
        field.onGhostChange = { [weak self] _ in self?.layoutGhostLabel() }
        root.addSubview(field)
        ghostLabel.lineBreakMode = .byTruncatingTail
        ghostLabel.isHidden = true
        ghostLabel.setAccessibilityIdentifier("fugue-path-browser-ghost")
        root.addSubview(ghostLabel)
        scroll.frame = NSRect(x: 6, y: 24, width: 348, height: 264)
        scroll.hasVerticalScroller = true; scroll.drawsBackground = false
        scroll.scrollerStyle = .overlay; scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        table.frame = NSRect(x: 0, y: 0, width: scroll.contentSize.width, height: scroll.contentSize.height)
        table.autoresizingMask = [.width]
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("path"))
        column.width = scroll.contentSize.width
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.style = .plain
        table.headerView = nil; table.rowHeight = 24; table.intercellSpacing = .zero
        table.backgroundColor = .clear
        table.delegate = self; table.dataSource = self
        table.target = self; table.action = #selector(clickedRow)
        table.setAccessibilityLabel("Paths")
        scroll.documentView = table
        root.addSubview(scroll)
        hintLabel.frame = NSRect(x: 12, y: 5, width: 336, height: 15)
        hintLabel.font = .systemFont(ofSize: 10.5)
        hintLabel.textColor = NSColor(rgb: colors.tertiary)
        hintLabel.stringValue = purpose == .insertPath
            ? "↑↓ navigate · ⇥ complete · ⏎ insert · ⌘⌫ remove"
            : "↑↓ navigate · ⇥ complete · ⏎ open · ⎋ clear"
        hintLabel.setAccessibilityIdentifier("fugue-path-browser-hints")
        root.addSubview(hintLabel)
        empty.frame = NSRect(x: 12, y: 240, width: 330, height: 24)
        empty.font = .systemFont(ofSize: 12); empty.textColor = NSColor(rgb: colors.secondary)
        root.addSubview(empty)
    }
    deinit { removeObservers() }

    func show(parent: NSWindow, anchor: NSRect) {
        guard !isOpen else { return }
        isOpen = true
        let bounds = parent.screen?.visibleFrame ?? parent.frame
        var frame = panel.frame
        frame.origin.x = min(max(bounds.minX, anchor.minX), bounds.maxX - frame.width)
        let below = anchor.minY - frame.height - 5
        frame.origin.y = below >= bounds.minY ? below : min(bounds.maxY - frame.height, anchor.maxY + 5)
        if purpose == .goToDirectory {
            frame.origin.x = min(max(bounds.minX, parent.frame.midX - frame.width / 2), bounds.maxX - frame.width)
            frame.origin.y = min(max(bounds.minY, parent.frame.midY - frame.height / 2), bounds.maxY - frame.height)
        }
        panel.setFrame(frame, display: false)
        parent.addChildWindow(panel, ordered: .above)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(field)
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSWindow.didResignKeyNotification, object: panel, queue: .main) {
            [weak self] _ in self?.close(restoringFocus: false)
        })
        for name in [NSWindow.willCloseNotification, NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
            observers.append(center.addObserver(forName: name, object: parent, queue: .main) { [weak self] _ in
                self?.close(restoringFocus: false)
            })
        }
        observers.append(center.addObserver(forName: NSApplication.didResignActiveNotification, object: NSApp, queue: .main) {
            [weak self] _ in self?.close(restoringFocus: false)
        })
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            if let self, event.window !== self.panel {
                self.close(restoringFocus: false)
            }
            return event
        }
        reload()
    }
    func close(restoringFocus: Bool = true) {
        guard isOpen else { return }
        isOpen = false
        reloadDebounceWorkItem?.cancel()
        reloadDebounceWorkItem = nil
        bumpGeneration()
        removeObservers()
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil); panel.close()
        onDismiss(restoringFocus)
    }
    @discardableResult
    private func bumpGeneration() -> Int {
        generation += 1
        let next = generation
        activeGeneration.withLock { $0 = next }
        return next
    }
    private func removeObservers() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor); self.clickMonitor = nil }
    }
    func setShowsRecentPaths(_ value: Bool) {
        guard value != showsRecentPaths else { return }
        showsRecentPaths = value
        reload()
    }
    func reload() {
        guard isOpen else { return }
        reloadDebounceWorkItem?.cancel()
        reloadDebounceWorkItem = nil
        let request = bumpGeneration()
        performReload(request: request)
    }
    private func scheduleDebouncedReload() {
        guard isOpen else { return }
        reloadDebounceWorkItem?.cancel()
        let request = bumpGeneration()
        loading = true
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.isOpen, self.generation == request else { return }
            self.reloadDebounceWorkItem = nil
            self.performReload(request: request)
        }
        reloadDebounceWorkItem = workItem
        let delay = Self.inputDebounceInterval
        if delay <= 0 {
            workItem.perform()
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
        }
    }
    private func performReload(request: Int) {
        guard isOpen, generation == request else { return }
        let query = field.stringValue
        let directory = directory, home = home, purpose = purpose
        let recents = purpose == .insertPath && showsRecentPaths ? LocalPathCatalog.recentPaths(defaults) : []
        loading = true; entries = []; table.reloadData()
        empty.stringValue = purpose == .insertPath ? "Loading paths…" : "Loading directories…"
        empty.isHidden = false
        let genLock = activeGeneration
        // Directory enumeration stays off the input thread; obsolete scans abort mid-loop and cannot replace a newer query.
        queue.async { [weak self] in
            let isCancelled = { genLock.withLock { $0 != request } }
            guard !isCancelled() else { return }
            let result = LocalPathCatalog.entries(
                query: query,
                base: directory,
                home: home,
                recents: recents,
                directoriesOnly: purpose == .goToDirectory,
                isCancelled: isCancelled
            )
            guard !isCancelled() else { return }
            DispatchQueue.main.async {
                guard let self, self.isOpen, self.generation == request else { return }
                self.loading = false; self.entries = result; self.table.reloadData()
                self.table.sizeLastColumnToFit()
                self.empty.stringValue = purpose == .insertPath ? "No matching paths" : "No matching directories"
                self.empty.isHidden = !result.isEmpty
                if !result.isEmpty { self.table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false) }
                self.refreshInlineCompletion()
            }
        }
    }
    var selected: PathCandidate? {
        !loading && entries.indices.contains(table.selectedRow) ? entries[table.selectedRow] : nil
    }
    func move(_ delta: Int) {
        guard isOpen, !loading, !entries.isEmpty else { return }
        let row = min(entries.count - 1, max(0, table.selectedRow + delta))
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        table.scrollRowToVisible(row)
        refreshInlineCompletion()
    }
    func complete() {
        guard isOpen, let selected else { return }
        field.stringValue = selected.input
        field.ghostSuffix = ""
        if let editor = field.currentEditor() as? NSTextView {
            let hadMarked = editor.hasMarkedText()
            editor.unmarkText()
            if hadMarked { editor.inputContext?.discardMarkedText() }
            editor.string = selected.input
            editor.setSelectedRange(NSRange(location: (selected.input as NSString).length, length: 0))
        }
        reload()
    }
    func submit() {
        guard isOpen, let selected else { return }
        let input: String
        if purpose == .goToDirectory {
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: selected.path, isDirectory: &directory), directory.boolValue else { reload(); return }
            input = selected.path
        } else {
            guard let escaped = LocalPathCatalog.escaped(selected.input) else { return }
            input = escaped
        }
        guard onInsert(input) else { close(); return }
        if purpose == .insertPath { LocalPathCatalog.remember(selected.path, defaults: defaults) }
        close()
    }
    func removeSelectedRecent() -> Bool {
        guard isOpen, let selected, selected.recent else { return false }
        LocalPathCatalog.removeRecent(selected.path, defaults: defaults)
        reload()
        return true
    }
    @objc private func clickedRow() { submit() }
    func controlTextDidChange(_ notification: Notification) {
        guard isOpen else { return }
        field.ghostSuffix = ""
        if (field.currentEditor() as? NSTextView)?.hasMarkedText() == true {
            layoutGhostLabel()
            return
        }
        scheduleDebouncedReload()
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard isOpen else { return false }
        switch NSStringFromSelector(commandSelector) {
        case "moveDown:": move(1)
        case "moveUp:": move(-1)
        case "insertTab:": complete()
        case "moveRight:":
            let sel = textView.selectedRange()
            guard !textView.hasMarkedText(),
                  !field.ghostSuffix.isEmpty,
                  sel.length == 0,
                  sel.location == (field.stringValue as NSString).length else { return false }
            complete()
        case "insertNewline:": submit()
        case "cancelOperation:":
            if purpose == .goToDirectory, !field.stringValue.isEmpty || textView.hasMarkedText() {
                let hadMarked = textView.hasMarkedText()
                textView.unmarkText()
                if hadMarked { textView.inputContext?.discardMarkedText() }
                field.stringValue = ""
                field.ghostSuffix = ""
                textView.string = ""
                reload()
            } else { close() }
        case "deleteToBeginningOfLine:": return removeSelectedRecent()
        default: return false
        }
        return true
    }
    private static let cellIdentifier = NSUserInterfaceItemIdentifier("FuguePathBrowserCell")
    private static let folderSymbol = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
    private static let docSymbol = NSImage(systemSymbolName: "doc", accessibilityDescription: nil)

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard entries.indices.contains(row) else { return nil }
        let entry = entries[row]
        let width = tableColumn?.width ?? tableView.bounds.width
        let cell: NSTableCellView
        let image: NSImageView
        let label: NSTextField
        if let reused = tableView.makeView(withIdentifier: Self.cellIdentifier, owner: self) as? NSTableCellView,
           let reusedImage = reused.imageView,
           let reusedLabel = reused.textField {
            cell = reused
            image = reusedImage
            label = reusedLabel
            if cell.frame.size.width != width {
                cell.frame = NSRect(x: 0, y: 0, width: width, height: 24)
            }
            label.frame = NSRect(x: 30, y: 4, width: max(0, width - 38), height: 17)
        } else {
            cell = NSTableCellView(frame: NSRect(x: 0, y: 0, width: width, height: 24))
            cell.identifier = Self.cellIdentifier
            image = NSImageView(frame: NSRect(x: 7, y: 4, width: 16, height: 16))
            image.contentTintColor = NSColor(rgb: colors.secondary)
            label = NSTextField(labelWithString: "")
            label.frame = NSRect(x: 30, y: 4, width: max(0, width - 38), height: 17)
            label.autoresizingMask = [.width]
            label.textColor = NSColor(rgb: colors.foreground)
            label.font = .systemFont(ofSize: 12)
            label.lineBreakMode = .byTruncatingMiddle
            cell.addSubview(image); cell.addSubview(label); cell.textField = label; cell.imageView = image
        }
        image.image = entry.directory ? Self.folderSymbol : Self.docSymbol
        label.stringValue = entry.name
        cell.setAccessibilityLabel(entry.name + (entry.directory ? ", folder" : ""))
        cell.toolTip = entry.recent ? "Recently used path. Press ⌘⌫ to remove from recents." : nil
        return cell
    }
}
