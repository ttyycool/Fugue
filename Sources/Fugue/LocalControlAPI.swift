import AppKit
import CTerminal
import Combine
import FugueCodingAgents
import FugueControlProtocol

/// The local subset of the control API, served over the control socket's
/// `call` operation and used by `fugue api`, `fugue do` scripts and
/// `fugue.session.*`. Methods with no Fugue equivalent are absent, so a call to
/// one fails with `method_not_found` instead of guessing.
enum LocalControlAPI {
    typealias Method = LocalControlAPICatalog.Method
    static var terminalCreator: String { LocalControlAPICatalog.terminalCreator }
    static var shellFlavor: String { LocalControlAPICatalog.shellFlavor }
    static var blockMethods: [Method] { LocalControlAPICatalog.blockMethods }
    static var methods: [Method] { LocalControlAPICatalog.methods }
    static func method(named name: String) -> Method? { LocalControlAPICatalog.method(named: name) }
    static func describe(_ method: Method) -> [String: Any] { LocalControlAPICatalog.describe(method) }
    static var help: [String: Any] { LocalControlAPICatalog.help }

    /// A parsed `fugue.layout` node.
    indirect enum Layout {
        struct Block {
            var command: [String]?
            var cwd: String?
            var input: String?
            var closeOnExit = false
            var label: String?
        }
        case block(Block)
        case split(horizontal: Bool, ratio: Double, before: Layout, after: Layout)
        static func parse(_ value: Any?) throws -> Layout {
            guard let node = value as? [String: Any] else {
                throw LocalControlFailure("bad_request: layout must be a table")
            }
            if let split = (node["split"] as? [String: Any]) ?? (node["type"] as? String == "split" ? node : nil) {
                let direction = split["direction"] as? String ?? "horizontal"
                guard direction == "horizontal" || direction == "vertical" else {
                    throw LocalControlFailure("bad_request: split direction must be horizontal or vertical")
                }
                let ratio = (split["ratio"] as? NSNumber)?.doubleValue ?? 0.5
                guard ratio > 0, ratio < 1 else {
                    throw LocalControlFailure("bad_request: ratio must be between 0 and 1")
                }
                return .split(
                    horizontal: direction == "horizontal", ratio: ratio,
                    before: try parse(split["before"] ?? split["first"]),
                    after: try parse(split["after"] ?? split["second"]))
            }
            let block = (node["block"] as? [String: Any]) ?? node
            if let flavor = block["flavor"] as? String,
                ![shellFlavor, terminalCreator, "shell", "terminal"].contains(flavor)
            {
                throw LocalControlFailure("not_found: no creator provides flavor " + flavor)
            }
            let options = block["options"] as? [String: Any] ?? [:]
            var result = Block()
            if let command = options["command"] {
                guard let argv = command as? [String], !argv.isEmpty, let first = argv.first, !first.isEmpty else {
                    throw LocalControlFailure("bad_request: command must be a list of strings")
                }
                result.command = argv
            }
            if let cwd = options["cwd"] {
                guard let path = cwd as? String, path.hasPrefix("/") else {
                    throw LocalControlFailure("bad_request: cwd must be an absolute path")
                }
                result.cwd = path
            }
            if let input = options["initial_input"] {
                guard let text = input as? String else {
                    throw LocalControlFailure("bad_request: initial_input must be a string")
                }
                result.input = text
            }
            if let exit = options["exit"] as? [String: Any], let close = exit["on_completion"] as? Bool {
                result.closeOnExit = close
            }
            if let label = block["label"] as? String { result.label = label }
            return .block(result)
        }
        var first: Block {
            switch self {
            case .block(let value): return value
            case .split(_, _, let before, _): return before.first
            }
        }
    }

    fileprivate static var closeOnExitCancellables: [UUID: AnyCancellable] = [:]
    static var activeCloseOnExitCount: Int { closeOnExitCancellables.count }
}

extension LocalControlRouter {
    private func string(_ args: [String: Any], _ key: String) throws -> String? {
        guard let value = args[key] else { return nil }
        if value is NSNull { return nil }
        guard let text = value as? String else {
            throw LocalControlFailure("bad_request: " + key + " must be a string")
        }
        return text
    }
    private func required(_ args: [String: Any], _ key: String) throws -> String {
        guard let value = try string(args, key), !value.isEmpty else {
            throw LocalControlFailure("bad_request: " + key + " is required")
        }
        return value
    }
    private func bool(_ args: [String: Any], _ key: String) -> Bool? {
        (args[key] as? NSNumber).flatMap { CFGetTypeID($0) == CFBooleanGetTypeID() ? $0.boolValue : nil }
    }
    private func liveSessions() -> [WorkspaceModel] {
        var seen = Set<UUID>()
        return (delegate?.allLiveModels ?? []).filter { !$0.isClosed && seen.insert($0.controlID).inserted }
    }
    private func session(_ args: [String: Any]) throws -> WorkspaceModel {
        if let raw = try string(args, "session_id") {
            let target = try id(raw, "session")
            guard let owner = liveSessions().first(where: { $0.controlID == target }) else {
                throw LocalControlFailure("session_not_found: " + raw)
            }
            return owner
        }
        for key in ["block_id", "anchor_id", "anchor_block_id"] {
            if let raw = try string(args, key), raw.hasPrefix("block:") || UUID(uuidString: raw) != nil {
                return try pane(raw).0.model
            }
        }
        if let raw = try string(args, "window_id") { return try windowLocation(raw, in: nil).model }
        return try resolveWorkspace(LocalControlRequest(op: "list"))
    }
    private func pane(_ raw: String) throws -> (Location, TerminalPane) {
        let target = try id(raw, "block")
        guard let location = locations.first(where: { $0.tab.paneIDs.contains(target) }),
            let pane = location.model.panes[target], !pane.isClosed
        else {
            throw LocalControlFailure("not_found: block " + raw)
        }
        return (location, pane)
    }
    private func windowLocation(_ raw: String, in owner: WorkspaceModel?) throws -> Location {
        let target = try id(raw, "window")
        guard
            let location = locations.first(where: { loc in
                loc.tab.id == target && (owner.map { loc.session == $0.controlID } ?? true)
            })
        else { throw LocalControlFailure("not_found: window " + raw) }
        return location
    }
    private func windows(_ owner: WorkspaceModel) -> [Location] { locations.filter { $0.session == owner.controlID } }
    private func activeWindow(_ owner: WorkspaceModel) throws -> Location {
        let all = windows(owner)
        guard let active = all.first(where: { $0.tab.id == owner.selectedTab }) ?? all.first else {
            throw LocalControlFailure("conflict: the session has no windows")
        }
        return active
    }
    private func serializedLayout(_ value: PaneLayout) -> [String: Any] {
        switch value {
        case .terminal(let id): return ["block": ["block_id": "block:" + id.uuidString]]
        case .split(let id, let axis, let ratio, let first, let second):
            return [
                "split": [
                    "split_id": "split:" + id.uuidString, "direction": axis == .columns ? "horizontal" : "vertical",
                    "ratio": ratio, "before": serializedLayout(first), "after": serializedLayout(second)
                ] as [String: Any]
            ]
        }
    }
    private func blockView(_ pane: TerminalPane, _ location: Location) -> [String: Any] {
        var value = block(pane, location: location)
        value["label"] = (pane.label as Any?) ?? NSNull()
        value["creator_name"] = LocalControlAPI.terminalCreator
        value["flavor"] = LocalControlAPI.shellFlavor
        value["placement"] = location.model.floatingGroup(for: pane.id) != nil ? "floating" : "tiled"
        return value
    }
    private func view(_ owner: WorkspaceModel) -> [String: Any] {
        let all = windows(owner)
        let windowValues = all.map { location -> [String: Any] in
            var value = window(location)
            var layers: [[String: Any]] = [
                [
                    "layer_id": "layer:" + location.tab.id.uuidString, "kind": "tiled",
                    "layout": serializedLayout(location.tab.layout)
                ]
            ]
            for group in location.tab.floating {
                var layer: [String: Any] = [
                    "layer_id": "layer:" + group.id.uuidString, "kind": "floating", "layout": serializedLayout(group.layout)
                ]
                if group.minimized { layer["state"] = "minimized" }
                layers.append(layer)
            }
            value["layers"] = layers
            value["layout"] = serializedLayout(location.tab.layout)
            value["blocks"] = nil
            return value
        }
        let blocks = all.flatMap { location in
            location.tab.paneIDs.compactMap { location.model.panes[$0] }.filter { !$0.isClosed }.map {
                blockView($0, location)
            }
        }
        let active = all.first(where: { $0.tab.id == owner.selectedTab }) ?? all.first
        return ([
            "session_id": "session:" + owner.controlID.uuidString, "label": owner.workspaceName,
            "revision": FugueEventBus.shared.revision(of: owner.controlID),
            "active_window_id": (active.map { "window:" + $0.tab.id.uuidString } as Any?) ?? NSNull(),
            "windows": windowValues, "blocks": blocks
        ] as [String: Any]).merging(hostFields(owner)) { _, new in new }
    }

    /// Creates the blocks of `layout` in `pane`'s place: `pane` becomes the
    /// first leaf and each split adds a pane beside it.
    private func realize(
        _ layout: LocalControlAPI.Layout, in pane: TerminalPane, model: WorkspaceModel, created: inout [UUID]
    ) throws {
        switch layout {
        case .block(let options):
            if let label = options.label { _ = try pane.setLabel(label) }
            if let input = options.input, !input.isEmpty { pane.send(Data(input.utf8)) }
            if options.closeOnExit { closeOnExit(pane, model: model) }
        case .split(let horizontal, let ratio, let before, let after):
            let first = after.first
            guard
                let added = model.split(
                    horizontal ? .right : .down, pane: pane.id,
                    command: first.command.map { TerminalLaunchCommand(arguments: $0) }, cwd: first.cwd,
                    ratio: 1 - ratio, applyAutobalance: false, focus: false)
            else {
                throw LocalControlFailure(model.error ?? "conflict: the pane is too small for that split")
            }
            created.append(added.id)
            try realize(before, in: pane, model: model, created: &created)
            try realize(after, in: added, model: model, created: &created)
        }
    }
    func closeOnExit(_ pane: TerminalPane, model: WorkspaceModel) {
        guard !pane.isClosed, !model.isClosed else { return }
        let key = UUID()
        let exited = pane.$exited.compactMap { $0 }.map { _ in true }.eraseToAnyPublisher()
        let closed = pane.objectWillChange.compactMap { [weak pane] _ -> Bool? in
            guard let pane else { return false }
            return pane.isClosed ? false : nil
        }.eraseToAnyPublisher()
        let removed = model.$tabs.dropFirst().compactMap { [weak pane, weak model] tabs -> Bool? in
            guard let pane, let model, !pane.isClosed, !model.isClosed,
                model.panes[pane.id] === pane,
                tabs.contains(where: { $0.paneIDs.contains(pane.id) })
            else { return false }
            return nil
        }.eraseToAnyPublisher()
        LocalControlAPI.closeOnExitCancellables[key] = Publishers.Merge3(exited, closed, removed).first().receive(
            on: RunLoop.main
        ).sink { [weak pane, weak model] shouldClose in
            LocalControlAPI.closeOnExitCancellables.removeValue(forKey: key)
            guard shouldClose, let pane, let model, !pane.isClosed, !model.isClosed, model.panes[pane.id] === pane,
                let tab = model.tabs.first(where: { $0.paneIDs.contains(pane.id) })
            else { return }
            model.closePaneInTab(tab.id, pane: pane.id)
        }
    }
    private func withSelectedTab<T>(_ location: Location, focus: Bool, _ body: () throws -> T) rethrows -> T {
        let model = location.model
        let previous = model.selectedTab
        if previous != location.tab.id { model.selectTab(location.tab.id) }
        defer {
            if !focus, let previous, previous != location.tab.id, model.tabs.contains(where: { $0.id == previous }) {
                model.selectTab(previous)
            }
        }
        return try body()
    }
    private func focus(_ location: Location, pane: UUID?) {
        guard let delegate else { return }
        let model = location.model
        if model.window == nil {
            delegate.hostWindow(for: model)?.setActiveSession(model)
        }
        if model.selectedTab != location.tab.id { model.selectTab(location.tab.id) }
        if let pane { model.focus(pane) }
    }
    private func moveDirection(_ args: [String: Any]) throws -> (PaneDirection, Bool) {
        let direction = try string(args, "direction") ?? "horizontal"
        let side = try string(args, "side") ?? "after"
        if let explicit = PaneDirection(rawValue: direction) { return (explicit, !explicit.insertsBefore) }
        guard ["horizontal", "vertical"].contains(direction), ["before", "after"].contains(side) else {
            throw LocalControlFailure("bad_request: direction must be horizontal or vertical and side before or after")
        }
        let after = side == "after"
        return (direction == "horizontal" ? (after ? .right : .left) : (after ? .down : .up), after)
    }
    private func ratio(_ args: [String: Any]) throws -> Double {
        guard let value = args["ratio"] else { return 0.5 }
        guard let number = (value as? NSNumber)?.doubleValue, number > 0, number < 1 else {
            throw LocalControlFailure("bad_request: ratio must be between 0 and 1")
        }
        return number
    }
    private func splitID(_ layout: PaneLayout, horizontal: Bool, before: UUID, after: UUID) -> UUID? {
        guard case .split(let id, let axis, _, let first, let second) = layout else { return nil }
        if let inner = splitID(first, horizontal: horizontal, before: before, after: after)
            ?? splitID(second, horizontal: horizontal, before: before, after: after)
        {
            return inner
        }
        return (axis == .columns) == horizontal && first.panes.contains(before) && second.panes.contains(after)
            ? id : nil
    }

    /// Runs one API method. Results are JSON-compatible.
    func call(_ method: String, _ args: [String: Any]) throws -> Any {
        precondition(Thread.isMainThread)
        let terminalPrefix = LocalControlAPI.terminalCreator + "."
        if method.hasPrefix(terminalPrefix) {
            return try blockMethod(String(method.dropFirst(terminalPrefix.count)), args)
        }
        switch method {
        case "session.list":
            return [
                "sessions": liveSessions().map {
                    (["session_id": "session:" + $0.controlID.uuidString, "label": $0.workspaceName] as [String: Any])
                        .merging(hostFields($0)) { _, new in new }
                }
            ]
        case "session.view":
            return view(try session(args))
        case "session.list_blocks":
            let owner = try session(args)
            let blocks = windows(owner).flatMap { location in
                location.tab.paneIDs.compactMap { location.model.panes[$0] }.filter { !$0.isClosed }.map {
                    blockView($0, location)
                }
            }
            return ["blocks": blocks.sorted { ($0["block_id"] as? String ?? "") < ($1["block_id"] as? String ?? "") }]
        case "session.describe_block":
            let (location, pane) = try pane(try required(args, "block_id"))
            var value = blockView(pane, location)
            value["api"] = ["methods": LocalControlAPI.blockMethods.map { ["name": $0.name, "summary": $0.summary] }]
            value["methods"] = LocalControlAPI.blockMethods.map(\.name)
            return value
        case "session.help", "help.all":
            return LocalControlAPI.help
        case "session.create":
            // In process there is nothing to wait on: a remote host's session is reported as accepted.
            return try createSession(args, reply: nil) ?? NSNull()
        case "session.new_window":
            let owner = try session(args)
            try admitted(owner)
            let layout = try LocalControlAPI.Layout.parse(args["layout"])
            let label = try string(args, "window_label") ?? string(args, "label")
            let first = layout.first
            let shouldFocus = bool(args, "focus") ?? true
            let old = Set(owner.panes.keys)
            owner.newTab(
                cwd: first.cwd, command: first.command.map { TerminalLaunchCommand(arguments: $0) }, label: label,
                focus: shouldFocus)
            guard let addedID = Set(owner.panes.keys).subtracting(old).first, let pane = owner.panes[addedID],
                let tab = owner.tabs.first(where: { $0.paneIDs.contains(addedID) })
            else { throw LocalControlFailure(owner.error ?? "Could not open a terminal") }
            var created = [addedID]
            try withSelectedTab(Location(model: owner, tab: tab), focus: shouldFocus) {
                try realize(layout, in: pane, model: owner, created: &created)
            }
            if shouldFocus { owner.focus(addedID) }
            return ["window_id": "window:" + tab.id.uuidString, "block_ids": created.map { "block:" + $0.uuidString }]
        case "session.new_split":
            let owner = try session(args)
            let anchorRaw = try string(args, "anchor_id") ?? string(args, "anchor_block_id") ?? string(args, "block_id")
            if anchorRaw != nil, args["window_id"] != nil {
                throw LocalControlFailure("bad_request: send anchor_id or window_id, not both")
            }
            let (location, anchor): (Location, TerminalPane)
            if let anchorRaw {
                (location, anchor) = try pane(anchorRaw)
            } else {
                let window =
                    try string(args, "window_id").map { try windowLocation($0, in: owner) } ?? activeWindow(owner)
                guard let focused = window.model.panes[window.tab.focused] else {
                    throw LocalControlFailure("not_found: focused block")
                }
                (location, anchor) = (window, focused)
            }
            try admitted(location.model)
            let layout = try LocalControlAPI.Layout.parse(args["layout"])
            let (direction, after) = try moveDirection(args)
            let share = try ratio(args)
            let shouldFocus = bool(args, "focus") ?? false
            let first = layout.first
            var created: [UUID] = []
            try withSelectedTab(location, focus: shouldFocus) {
                guard
                    let added = location.model.split(
                        direction, pane: anchor.id, command: first.command.map { TerminalLaunchCommand(arguments: $0) },
                        cwd: first.cwd, ratio: after ? 1 - share : share, applyAutobalance: false, focus: shouldFocus)
                else {
                    throw LocalControlFailure(location.model.error ?? "conflict: the pane is too small for that split")
                }
                created.append(added.id)
                try realize(layout, in: added, model: location.model, created: &created)
            }
            return [
                "anchor_block_id": "block:" + anchor.id.uuidString,
                "block_ids": created.map { "block:" + $0.uuidString },
                "revision": FugueEventBus.shared.revision(of: owner.controlID)
            ]
        case "session.new_layer":
            let owner = try session(args)
            let window = try string(args, "window_id").map { try windowLocation($0, in: owner) } ?? activeWindow(owner)
            try admitted(window.model)
            let layout = try LocalControlAPI.Layout.parse(args["layout"])
            let first = layout.first
            let shouldFocus = bool(args, "focus") ?? false
            var created: [UUID] = []
            try withSelectedTab(window, focus: shouldFocus) {
                let model = window.model
                guard
                    let added = model.split(
                        .right, pane: window.tab.focused,
                        command: first.command.map { TerminalLaunchCommand(arguments: $0) }, cwd: first.cwd,
                        applyAutobalance: false, focus: false)
                else {
                    throw LocalControlFailure(model.error ?? "conflict: the window has no room for a new pane")
                }
                let previous = model.tabs.first { $0.id == window.tab.id }?.focused
                model.toggleFloating(added.id)
                if !shouldFocus, let previous, model.panes[previous] != nil { model.focus(previous) }
                created.append(added.id)
                try realize(layout, in: added, model: model, created: &created)
            }
            let group = window.model.floatingGroup(for: created[0])
            return [
                "window_id": "window:" + window.tab.id.uuidString,
                "layer_id": (group.map { "layer:" + $0.id.uuidString } as Any?) ?? NSNull(),
                "block_ids": created.map { "block:" + $0.uuidString }
            ]
        case "session.close_window":
            let owner = try session(args)
            let window = try string(args, "window_id").map { try windowLocation($0, in: owner) } ?? activeWindow(owner)
            try admitted(window.model)
            window.model.closeTab(window.tab.id)
            return ["window_id": "window:" + window.tab.id.uuidString]
        case "session.close_layer":
            let owner = try session(args)
            let raw = try required(args, "layer_id")
            let target = try id(raw, "layer")
            for location in windows(owner) {
                if let group = location.tab.floating.first(where: { $0.id == target }) {
                    try admitted(location.model)
                    for id in group.layout.panes { location.model.closePaneInTab(location.tab.id, pane: id) }
                    return ["layer_id": raw]
                }
                if location.tab.id == target {
                    throw LocalControlFailure("bad_request: close the window with session.close_window")
                }
            }
            throw LocalControlFailure("not_found: layer " + raw)
        case "session.move_block":
            let (source, _) = try pane(try required(args, "block_id"))
            let (target, anchor) = try pane(try required(args, "anchor_block_id"))
            guard source.model === target.model else {
                throw LocalControlFailure("conflict: Fugue cannot move a pane across separate workspace windows")
            }
            try admitted(source.model)
            let (direction, after) = try moveDirection(args)
            let share = try ratio(args)
            let blockID = try id(try required(args, "block_id"), "block")
            do {
                try source.model.movePaneBeside(
                    source: blockID, target: anchor.id, direction: direction, ratio: after ? 1 - share : share,
                    focus: false)
            } catch { throw LocalControlFailure(error.localizedDescription) }
            return ["block_id": "block:" + blockID.uuidString, "anchor_block_id": "block:" + anchor.id.uuidString]
        case "session.swap_blocks":
            let (first, a) = try pane(try required(args, "block_id"))
            let (second, b) = try pane(try required(args, "other_block_id"))
            guard a.id != b.id else { throw LocalControlFailure("bad_request: the blocks are the same") }
            guard first.model === second.model else {
                throw LocalControlFailure("conflict: both blocks must be in the same workspace window")
            }
            try admitted(first.model)
            do { try first.model.swapPanes(a.id, b.id) } catch { throw LocalControlFailure(error.localizedDescription) }
            return ["block_id": "block:" + a.id.uuidString, "other_block_id": "block:" + b.id.uuidString]
        case "session.float_block":
            let (location, pane) = try pane(try required(args, "block_id"))
            guard location.model.floatingGroup(for: pane.id) == nil else {
                throw LocalControlFailure("bad_request: the block is already floating")
            }
            try admitted(location.model)
            try withSelectedTab(location, focus: false) {
                guard location.model.canToggleFloating(pane.id) else {
                    throw LocalControlFailure("conflict: this pane can't float")
                }
                let previous = location.model.tabs.first { $0.id == location.tab.id }?.focused
                location.model.toggleFloating(pane.id)
                if let previous, previous != pane.id { location.model.focus(previous) }
            }
            let group = location.model.floatingGroup(for: pane.id)
            return [
                "block_id": "block:" + pane.id.uuidString,
                "layer_id": (group.map { "layer:" + $0.id.uuidString } as Any?) ?? NSNull()
            ]
        case "session.zoom_block":
            let owner = try session(args)
            let target: (Location, TerminalPane)
            if let raw = try string(args, "block_id") {
                target = try pane(raw)
            } else {
                let window =
                    try string(args, "window_id").map { try windowLocation($0, in: owner) } ?? activeWindow(owner)
                guard let focused = window.model.panes[window.tab.focused] else {
                    throw LocalControlFailure("not_found: focused block")
                }
                target = (window, focused)
            }
            try admitted(target.0.model)
            if args["block_id"] != nil { focus(target.0, pane: target.1.id) }
            do {
                let zoomed = try target.0.model.setZoom(pane: target.1.id, enabled: bool(args, "zoom"))
                return ["block_id": "block:" + target.1.id.uuidString, "zoomed": zoomed]
            } catch { throw LocalControlFailure(error.localizedDescription) }
        case "session.resize_pane":
            if let raw = try string(args, "block_id"),
                let direction = try string(args, "direction").flatMap(PaneDirection.init(rawValue:))
            {
                let (location, pane) = try pane(raw)
                try admitted(location.model)
                let amount = (args["amount"] as? NSNumber)?.doubleValue ?? 5
                guard location.model.resizePane(pane.id, direction: direction, amount: amount) else {
                    throw LocalControlFailure("bad_request: no split divider in that direction")
                }
                return ["block_id": "block:" + pane.id.uuidString]
            }
            let direction = try required(args, "direction")
            guard direction == "horizontal" || direction == "vertical" else {
                throw LocalControlFailure("bad_request: direction must be horizontal or vertical")
            }
            let (location, before) = try pane(try required(args, "before_block_id"))
            let (other, after) = try pane(try required(args, "after_block_id"))
            guard before.id != after.id else { throw LocalControlFailure("bad_request: the blocks are the same") }
            guard let share = (args["ratio"] as? NSNumber)?.doubleValue, share > 0, share < 1 else {
                throw LocalControlFailure("bad_request: ratio must be between 0 and 1")
            }
            guard location.model === other.model, location.tab.id == other.tab.id,
                let index = location.model.tabs.firstIndex(where: { $0.id == location.tab.id })
            else {
                throw LocalControlFailure("bad_request: the blocks are in different windows")
            }
            try admitted(location.model)
            let tab = location.model.tabs[index]
            let horizontal = direction == "horizontal"
            if let split = splitID(tab.layout, horizontal: horizontal, before: before.id, after: after.id) {
                location.model.tabs[index].layout = tab.layout.resizing(split, ratio: share)
            } else if let group = tab.floating.firstIndex(where: {
                splitID($0.layout, horizontal: horizontal, before: before.id, after: after.id) != nil
            }),
                let split = splitID(
                    tab.floating[group].layout, horizontal: horizontal, before: before.id, after: after.id)
            {
                location.model.tabs[index].floating[group].layout = tab.floating[group].layout.resizing(
                    split, ratio: share)
            } else {
                throw LocalControlFailure("bad_request: no split between those blocks matches")
            }
            return ["revision": FugueEventBus.shared.revision(of: location.session)]
        case "session.move_window":
            let owner = try session(args)
            let location = try windowLocation(try required(args, "window_id"), in: owner)
            let model = location.model
            try admitted(model)
            guard let from = model.tabs.firstIndex(where: { $0.id == location.tab.id }) else {
                throw LocalControlFailure("not_found: window")
            }
            // The tab menu's Move Tab to: another session, a new session or a new window.
            if let raw = try string(args, "to_session_id") {
                let target = try id(raw, "session")
                guard let destination = liveSessions().first(where: { $0.controlID == target }) else {
                    throw LocalControlFailure("session_not_found: " + raw)
                }
                guard destination !== model else {
                    throw LocalControlFailure("bad_request: the window is already in that session")
                }
                try admitted(destination)
                guard model.moveTab(location.tab.id, to: destination) else {
                    throw LocalControlFailure("conflict: the window can't move to that session")
                }
                return [
                    "window_id": "window:" + location.tab.id.uuidString,
                    "session_id": "session:" + destination.controlID.uuidString,
                    "index": (destination.tabs.firstIndex { $0.id == location.tab.id } ?? 0) + 1
                ]
            }
            if let to = try string(args, "to") {
                switch to {
                case "new_session":
                    // `select: false` (Fugue Agents) leaves the window showing what it shows.
                    let select = bool(args, "select") ?? true
                    guard let created = model.moveTabToNewSession(location.tab.id, select: select) else {
                        throw LocalControlFailure("conflict: the session's only window can't move to a new session")
                    }
                    return [
                        "window_id": "window:" + location.tab.id.uuidString,
                        "session_id": "session:" + created.controlID.uuidString,
                        "index": 1
                    ]
                case "new_window":
                    guard let window = model.presentTab(location.tab.id) else {
                        throw LocalControlFailure("conflict: the window can't open in a window of its own")
                    }
                    return [
                        "window_id": "window:" + location.tab.id.uuidString,
                        "session_id": "session:" + window.model.controlID.uuidString,
                        "index": 1
                    ]
                default:
                    throw LocalControlFailure("bad_request: to must be new_session or new_window")
                }
            }
            // The tab menu's Move Tab Up / Down: one place, nothing at either end.
            if let step = (args["step"] as? NSNumber)?.intValue {
                guard step == -1 || step == 1 else { throw LocalControlFailure("bad_request: step must be -1 or 1") }
                let moved = model.canMoveTab(step, tab: location.tab.id)
                if moved, !model.moveTab(step, tab: location.tab.id) {
                    throw LocalControlFailure("conflict: the server could not reorder the session's windows")
                }
                return [
                    "window_id": "window:" + location.tab.id.uuidString,
                    "index": (model.tabs.firstIndex { $0.id == location.tab.id } ?? from) + 1,
                    "moved": moved
                ]
            }
            var tabs = model.tabs
            let tab = tabs.remove(at: from)
            if let before = try string(args, "before_window_id") {
                let target = try id(before, "window")
                guard target != tab.id else {
                    throw LocalControlFailure("bad_request: a window can't move before itself")
                }
                guard let index = tabs.firstIndex(where: { $0.id == target }) else {
                    throw LocalControlFailure("not_found: window " + before)
                }
                tabs.insert(tab, at: index)
            } else if let index = (args["index"] as? NSNumber)?.intValue {
                guard index >= 1 else { throw LocalControlFailure("bad_request: index counts from one") }
                tabs.insert(tab, at: min(index - 1, tabs.count))
            } else {
                tabs.append(tab)
            }
            guard model.reorderTabs(tabs.map(\.id)) else {
                throw LocalControlFailure("conflict: the server could not reorder the session's windows")
            }
            return [
                "window_id": "window:" + tab.id.uuidString,
                "index": (model.tabs.firstIndex { $0.id == tab.id } ?? 0) + 1
            ]
        case "session.focus_block":
            let (location, pane) = try pane(try required(args, "block_id"))
            try admitted(location.model)
            focus(location, pane: pane.id)
            return ["block_id": "block:" + pane.id.uuidString]
        case "session.focus_window":
            let owner = try session(args)
            let location = try windowLocation(try required(args, "window_id"), in: owner)
            try admitted(location.model)
            focus(location, pane: nil)
            return ["window_id": "window:" + location.tab.id.uuidString]
        case "session.focus_direction":
            let owner = try session(args)
            guard let direction = try string(args, "direction").flatMap(PaneDirection.init(rawValue:)) else {
                throw LocalControlFailure("bad_request: direction must be left, right, up or down")
            }
            let window = try activeWindow(owner)
            try admitted(window.model)
            window.model.focusPane(direction)
            return ["block_id": "block:" + (window.model.currentTab?.focused.uuidString ?? "")]
        case "session.focus_next_pane", "session.focus_previous_pane":
            let owner = try session(args)
            let window = try activeWindow(owner)
            try admitted(window.model)
            guard let tab = window.model.tabs.first(where: { $0.id == window.tab.id }) else {
                throw LocalControlFailure("not_found: window")
            }
            let order = tab.visiblePaneIDs
            let step = method.hasSuffix("next_pane") ? 1 : -1
            if let index = order.firstIndex(of: tab.focused) {
                var next = index + step
                if bool(args, "wrap") == true { next = (next + order.count) % order.count }
                if order.indices.contains(next) { window.model.focus(order[next]) }
            }
            return ["block_id": "block:" + (window.model.tabs.first { $0.id == tab.id }?.focused.uuidString ?? "")]
        case "session.focus_next_window", "session.focus_previous_window":
            let owner = try session(args)
            let all = windows(owner)
            try admitted(owner)
            guard !all.isEmpty else { throw LocalControlFailure("conflict: the session has no windows") }
            let step = method.hasSuffix("next_window") ? 1 : -1
            if let index = all.firstIndex(where: { $0.tab.id == owner.selectedTab }) {
                var next = index + step
                if bool(args, "wrap") == true { next = (next + all.count) % all.count }
                if all.indices.contains(next) { focus(all[next], pane: nil) }
            }
            return ["window_id": (owner.selectedTab.map { "window:" + $0.uuidString } as Any?) ?? NSNull()]
        case "session.set_label":
            let owner = try session(args)
            try admitted(owner)
            return [
                "session_id": "session:" + owner.controlID.uuidString,
                "label": try owner.setWorkspaceName(try string(args, "label") ?? "")
            ]
        case "session.set_window_label":
            let owner = try session(args)
            let location = try windowLocation(try required(args, "window_id"), in: owner)
            try admitted(location.model)
            let label = try location.model.setTabLabel(location.tab.id, label: try string(args, "label") ?? "")
            return ["window_id": "window:" + location.tab.id.uuidString, "label": label ?? ""]
        case "session.set_window_muted":
            let owner = try session(args)
            let location = try windowLocation(try required(args, "window_id"), in: owner)
            try admitted(location.model)
            guard let muted = bool(args, "muted") else { throw LocalControlFailure("bad_request: muted must be true or false") }
            location.model.setTabMuted(location.tab.id, muted: muted)
            return ["window_id": "window:" + location.tab.id.uuidString, "muted": location.model.isTabMuted(location.tab.id)]
        case "session.web_shell_link":
            // The tab menu's Copy Web Shell Link: the link that opens this block in a browser.
            let target: (Location, TerminalPane)
            if let raw = try string(args, "block_id") {
                target = try pane(raw)
            } else {
                let owner = try session(args)
                let window = try windowLocation(try required(args, "window_id"), in: owner)
                guard let focused = window.model.panes[window.tab.focused] else {
                    throw LocalControlFailure("not_found: focused block")
                }
                target = (window, focused)
            }
            let (location, pane) = target
            let url = MainActor.assumeIsolated { () -> String? in
                guard location.model.offersWebShellLink else { return nil }
                return location.model.resolvedFeishuBridge.permanentWebShellURL(for: pane.id)
            }
            guard let url else { throw LocalControlFailure("conflict: Web Shell is off") }
            return ["block_id": "block:" + pane.id.uuidString, "url": url]
        case "session.set_block_label":
            let (location, pane) = try pane(try required(args, "block_id"))
            try admitted(location.model)
            let label = try pane.setLabel(try string(args, "label") ?? "")
            return ["block_id": "block:" + pane.id.uuidString, "label": (label as Any?) ?? NSNull()]
        case "session.move":
            let owner = try session(args)
            let store = owner.sessionStore
            guard var index = store.index(of: owner.controlID) else { throw LocalControlFailure("not_found: session") }
            // The session header's Move Session Up / Down: one place, nothing at either end.
            if let step = (args["step"] as? NSNumber)?.intValue {
                guard step == -1 || step == 1 else { throw LocalControlFailure("bad_request: step must be -1 or 1") }
                try admitted(owner)
                let moved = owner.moveSessionInStore(step)
                return [
                    "session_id": "session:" + owner.controlID.uuidString,
                    "index": (store.index(of: owner.controlID) ?? index) + 1,
                    "moved": moved
                ]
            }
            var destination: Int
            if let before = try string(args, "before_session_id") {
                let target = try id(before, "session")
                guard target != owner.controlID else {
                    return ["session_id": "session:" + owner.controlID.uuidString, "index": index + 1]
                }
                guard let other = store.index(of: target) else {
                    throw LocalControlFailure("session_not_found: " + before)
                }
                destination = other > index ? other - 1 : other
            } else if let position = (args["index"] as? NSNumber)?.intValue {
                guard position >= 1 else { throw LocalControlFailure("bad_request: index counts from one") }
                destination = min(position - 1, store.sessions.count - 1)
            } else {
                destination = store.sessions.count - 1
            }
            while index != destination {
                let step = destination > index ? 1 : -1
                guard owner.moveSessionInStore(step) else { break }
                index += step
            }
            return [
                "session_id": "session:" + owner.controlID.uuidString,
                "index": (store.index(of: owner.controlID) ?? index) + 1
            ]
        case "session.destroy":
            let owner = try session(args)
            guard args["session_id"] != nil else { throw LocalControlFailure("bad_request: session_id is required") }
            try admitted(owner)
            let id = "session:" + owner.controlID.uuidString
            owner.closeSession(owner.controlID)
            return ["session_id": id]
        case "block.method":
            var inner = (args["args"] as? [String: Any]) ?? [:]
            if inner["block_id"] == nil { inner["block_id"] = args["block_id"] }
            return try blockMethod(try required(args, "method"), inner)
        case "block.close":
            let (location, pane) = try pane(try required(args, "block_id"))
            try admitted(location.model)
            location.model.closePaneInTab(location.tab.id, pane: pane.id)
            return ["block_id": "block:" + pane.id.uuidString]
        case "server.config_reload":
            guard let controller = delegate?.shortcutController else {
                throw LocalControlFailure("Configuration is unavailable")
            }
            controller.reloadConfiguration(asynchronously: false)
            return [
                "path": controller.configurationURL?.path ?? "", "generation": controller.revision,
                "error": (controller.configurationError as Any?) ?? NSNull(),
                "diagnostics": controller.configurationDiagnostics.map(\.jsonObject)
            ]
        case "client.keymap":
            guard let controller = delegate?.shortcutController else {
                throw LocalControlFailure("Configuration is unavailable")
            }
            var bindings: [[String: Any]] = []
            for action in controller.actions {
                for keys in controller.bindings(for: action.id) {
                    bindings.append([
                        "keys": keys.map(\.label), "action": action.id, "title": action.title,
                        "category": action.category
                    ])
                }
            }
            return [
                "path": controller.configurationURL?.path ?? "", "generation": controller.revision,
                "bindings": bindings, "modes": controller.activeModeNames,
                "diagnostics": controller.configurationDiagnostics.map(\.jsonObject)
            ]
        case "client.update.status":
            return MainActor.assumeIsolated { FugueAppUpdater.shared.statusSnapshot() }
        case "client.update.check":
            return MainActor.assumeIsolated {
                FugueAppUpdater.shared.checkForUpdates()
                return FugueAppUpdater.shared.statusSnapshot()
            }
        case "client.update.install", "client.update.accept":
            return MainActor.assumeIsolated {
                let started = FugueAppUpdater.shared.installUpdateNow()
                var snap = FugueAppUpdater.shared.statusSnapshot()
                snap["started"] = started
                return snap
            }
        case "client.update.accept_when_idle":
            return MainActor.assumeIsolated {
                let scheduled = FugueAppUpdater.shared.scheduleRelaunchWhenIdle()
                var snap = FugueAppUpdater.shared.statusSnapshot()
                snap["scheduled"] = scheduled
                return snap
            }
        case "client.update.set_automation":
            guard let raw = try string(args, "automation"),
                  let mode = AppUpdateAutomation(rawValue: raw) else {
                throw LocalControlFailure("bad_request: automation must be notify, download, or install")
            }
            return MainActor.assumeIsolated {
                FugueAppUpdater.shared.automation = mode
                if let model = delegate?.active {
                    model.updateAutomation = mode
                }
                return FugueAppUpdater.shared.statusSnapshot()
            }
        default:
            throw LocalControlFailure("method_not_found: " + method)
        }
    }

    private func blockMethod(_ name: String, _ args: [String: Any]) throws -> Any {
        guard let raw = try string(args, "block_id") else {
            throw LocalControlFailure("bad_request: block_id is required")
        }
        let (location, pane) = try pane(raw)
        let blockID = "block:" + pane.id.uuidString
        switch name {
        case "format":
            let format = try string(args, "format") ?? "text"
            guard format == "text" else {
                throw LocalControlFailure("bad_request: Fugue can format a terminal only as text")
            }
            var text = pane.capture()
            if bool(args, "trim") == true {
                var lines = text.components(separatedBy: "\n")
                while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeLast() }
                text = lines.joined(separator: "\n") + "\n"
            }
            return ["block_id": blockID, "format": "text", "text": text]
        case "process":
            let metrics = pane.controlMetrics
            let pidValue: Any = metrics.pid > 0 ? Int(metrics.pid) : NSNull()
            let exitCodeValue: Any = pane.exited.map { Int($0) } ?? NSNull()
            let foregroundValue: Any =
                pane.exited == nil
                ? ["name": pane.programName, "cwd": pane.currentDirectory()] as [String: Any]
                : NSNull()
            return ["block_id": blockID, "pid": pidValue, "exit_code": exitCodeValue, "foreground": foregroundValue]
        case "pwd":
            let path = pane.currentDirectory()
            return ["block_id": blockID, "pwd": FugueEventBus.fileURL(path), "path": path]
        case "title":
            let labelValue: Any = pane.label ?? NSNull()
            return ["block_id": blockID, "title": pane.title, "label": labelValue]
        case "size":
            let metrics = pane.controlMetrics
            return [
                "block_id": blockID, "columns": Int(metrics.columns), "rows": Int(metrics.rows),
                "cell_width": Int(metrics.cellWidth), "cell_height": Int(metrics.cellHeight),
                "width": Int(metrics.columns) * Int(metrics.cellWidth),
                "height": Int(metrics.rows) * Int(metrics.cellHeight)
            ]
        case "write":
            guard let data = try string(args, "data") else {
                throw LocalControlFailure("bad_request: data is required")
            }
            try admitted(location.model)
            guard pane.acceptsInput else { throw LocalControlFailure("conflict: the terminal has exited") }
            guard data.isEmpty || pane.send(Data(data.utf8)) else {
                throw LocalControlFailure("conflict: " + LocalControlRouter.inputQueueFull)
            }
            return ["block_id": blockID, "written": data.utf8.count]
        case "reset":
            try admitted(location.model)
            tc_terminal_reset(pane.engine)
            pane.view?.needsDisplay = true
            return ["block_id": blockID]
        case "resize":
            throw LocalControlFailure("conflict: a Fugue pane's size follows its window; use session.resize_pane")
        case "program_status":
            var records: [String: Any] = [:]
            for (id, status) in pane.statuses {
                records[id] = FugueEventBus.statusRecord(status, seen: pane.reportSeen(id), updatedAt: true)
            }
            var result: [String: Any] = ["block_id": blockID, "records": records]
            if let activity = pane.serverActivity { result["activity"] = activity.relayJSON }
            return result
        // `mark_seen` is one of the forwarded activity methods (LocalControlForwarding): the
        // server's seen with activity.v1, else Fugue's own seen (and an older server's).
        case _ where LocalControlRouter.forwardedBlockMethods.contains(name):
            // In-process callers (`fugue do` scripts) wait here; the control socket forwards
            // these off the main thread (`LocalControlServer`).
            return try forwardedCall(name, args).perform(timeout: LocalControlForwardedCall.inProcessTimeout)
        case "agent_hook":
            // Called by an agent's own hook (`fugue block call agent_hook`), inheriting FUGUE_PANE.
            guard let agent = try string(args, "agent"), let event = try string(args, "event") else {
                throw LocalControlFailure("bad_request: agent and event are required")
            }
            let source = try string(args, "source")
            let sessionID = try string(args, "session_id")
            let model = location.model
            let paneID = pane.id
            let tabID = location.tab.id
            let outcome: (handled: Bool, windowLabel: String) = MainActor.assumeIsolated {
                func currentWindowLabel() -> String {
                    model.tabs.first(where: { $0.id == tabID })?.label ?? ""
                }
                // Reject hooks from a foreign child coding agent spawned inside this pane (e.g.
                // `agy -p` or `codex exec` launched by Claude Code's Bash tool inheriting FUGUE_PANE).
                if let liveProgramAgent = CodingAgent.detect(programName: pane.programName),
                   let hookAgent = CodingAgent.parse(agent),
                   liveProgramAgent != hookAgent {
                    return (false, currentWindowLabel())
                }
                let normalizedEvent = event.lowercased().replacingOccurrences(of: "_", with: "")
                let normalizedSource = source?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let hookCodingAgent = CodingAgent.parse(agent)
                let hookSessionKey: String? = {
                    guard let hookCodingAgent,
                          let trimmedID = sessionID?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !trimmedID.isEmpty else { return nil }
                    return "\(hookCodingAgent.rawValue):\(trimmedID)"
                }()
                var clearHandled = false
                if normalizedEvent == "sessionstart" {
                    if normalizedSource == "clear" {
                        pane.markAgentSessionCleared()
                        if let hookSessionKey { pane.lastObservedHookSessionKey = hookSessionKey }
                        model.localTabClearMonitor.cancelPending(for: paneID)
                        if SessionClearTabNamingPreference.isEnabled(model.preferencesStore.defaults) {
                            _ = model.applySessionClearTabPlaceholder(
                                forPaneID: paneID,
                                detectedAgent: hookCodingAgent
                            )
                        }
                        clearHandled = true
                    } else if normalizedSource == "resume" || normalizedSource == "compact" {
                        model.localTabClearMonitor.cancelPending(for: paneID)
                        if let hookSessionKey { pane.lastObservedHookSessionKey = hookSessionKey }
                    }
                }
                let statusHandled = pane.receiveAgentHook(agent: agent, event: event)
                let bridgeHandled = model.feishuBridge?.handleAgentHook(
                    paneID: paneID,
                    agent: agent,
                    event: event,
                    source: source,
                    sessionID: sessionID
                ) ?? false
                var localStartHandled = false
                if normalizedEvent == "sessionstart",
                   !bridgeHandled,
                   normalizedSource == nil || normalizedSource == "startup" {
                    localStartHandled = model.localTabClearMonitor.handleUnboundSessionStartHook(
                        pane: pane,
                        in: model,
                        agent: agent,
                        source: source,
                        sessionID: sessionID
                    )
                }
                return (clearHandled || statusHandled || bridgeHandled || localStartHandled, currentWindowLabel())
            }
            return ["block_id": blockID, "handled": outcome.handled, "window_label": outcome.windowLabel]
        default:
            throw LocalControlFailure("method_not_found: " + LocalControlAPI.terminalCreator + "." + name)
        }
    }
}

extension WorkspaceModel {
    /// One step in the shared session order, without changing any selection.
    func moveSessionInStore(_ direction: Int) -> Bool {
        let moved = sessionStore.moveSession(controlID, direction: direction)
        if moved { objectWillChange.send() }
        return moved
    }
}
