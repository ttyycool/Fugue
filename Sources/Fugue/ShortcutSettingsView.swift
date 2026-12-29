import AppKit
import SwiftUI

struct ShortcutSettingsView: View {
    /// Redraws when the interface language changes (`L()` reads it outside SwiftUI).
    @Environment(\.locale) private var interfaceLocale
    @Environment(\.settingsInk) private var ink
    @ObservedObject var controller: ShortcutController
    var isValid: () -> Bool = { true }
    @State private var filter = ""
    @StateObject private var recording = ShortcutRecordingSession()
    private var filtered: [ShortcutAction] { controller.search(filter) }
    private var modeSections: [ShortcutModeSection] { controller.modeSections(matching: filter) }
    private enum CatalogRow {
        case action(ShortcutAction)
        case header(String, recordable: Bool)
        case variant(ShortcutAction?, label: String, fixed: String?)
    }
    private struct CatalogSection {
        let title: String
        let rows: [CatalogRow]
        let detail: String?
    }
    /// Sections in reference app's order; configuration-file actions follow.
    private var catalogSections: [CatalogSection] {
        let visible = Dictionary(filtered.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let searching = !filter.trimmingCharacters(in: .whitespaces).isEmpty
        var result: [CatalogSection] = []
        for section in ShortcutCatalog.sections {
            var rows: [CatalogRow] = []
            var detail: String?
            for item in section.items {
                switch item {
                case .action(let id, _, let note):
                    if let action = visible[id] {
                        rows.append(.action(action))
                        if note != nil { detail = note }
                    }
                case .group(let title, let variants):
                    let matched = variants.filter { variant in
                        variant.id.map { visible[$0] != nil }
                            ?? (!searching
                                || ShortcutCatalog.matches(
                                    title + " " + variant.argument + " " + (variant.fixedKey ?? ""), filter: filter))
                    }
                    if !matched.isEmpty || (!searching && false) {
                        rows.append(.header(title, recordable: matched.allSatisfy(\.readOnly)))
                        rows += matched.map { variant in
                            if variant.readOnly {
                                let key =
                                    variant.fixedKey ?? variant.id.map {
                                        controller.sequence(for: $0).map(\.label).joined(separator: "  ")
                                    } ?? ""
                                return .variant(nil, label: variant.argument, fixed: key)
                            }
                            return .variant(variant.id.flatMap { visible[$0] }, label: variant.argument, fixed: nil)
                        }
                    }
                case .argumentsOnly(let title):
                    if !searching || ShortcutCatalog.matches(title, filter: filter) {
                        rows.append(.header(title, recordable: false))
                    }
                }
            }
            if !rows.isEmpty { result.append(CatalogSection(title: section.title, rows: rows, detail: detail)) }
        }
        let native = Set(controller.nativeActionIDs)
        let configured = filtered.filter { !native.contains($0.id) && !ShortcutCatalog.listedIDs.contains($0.id) }
        if !configured.isEmpty {
            result.append(CatalogSection(title: "Configuration", rows: configured.map { .action($0) }, detail: nil))
        }
        return result
    }
    @ViewBuilder private func catalogRow(_ row: CatalogRow) -> some View {
        switch row {
        case .action(let action):
            ShortcutSettingsRow(action: action, controller: controller, recording: recording, isValid: isValid)
        case .header(let title, let listsKeys):
            HStack {
                Text(L(title))
                Spacer()
                if !listsKeys {
                    Image(systemName: "info.circle").foregroundStyle(.secondary)
                        .help("Bindable only with arguments, from your configuration file")
                        .accessibilityElement().accessibilityLabel("Why this shortcut can't be recorded")
                        .accessibilityAddTraits(.isButton)
                }
            }.padding(.horizontal, 10).padding(.vertical, 8).frame(minHeight: 40)
        case .variant(let action, let label, let fixed):
            if let action {
                ShortcutSettingsRow(
                    action: action, controller: controller, recording: recording, isValid: isValid,
                    detail: label.hasPrefix("index:") ? label : nil)
            } else {
                HStack {
                    Text(fixed ?? "").font(.system(size: 12, weight: .medium)).padding(.horizontal, 8).frame(
                        minWidth: 56, minHeight: 22
                    )
                    .background(Color.primary.opacity(0.10), in: RoundedRectangle(cornerRadius: 5))
                    Text(label).font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary)
                    Spacer()
                }.padding(.leading, 24).padding(.trailing, 10).padding(.vertical, 6)
                    .accessibilityElement(children: .combine)
            }
        }
    }
    private var conflictTitle: String {
        guard let proposal = recording.conflict else { return "" }
        return proposal.sources.map { source in
            "\(proposal.stroke.label) is \(source.action.title), from \(source.originTitle)."
        }.joined(separator: "\n")
    }
    private var showingConflict: Binding<Bool> {
        Binding(
            get: { recording.conflict != nil },
            set: { value in
                guard !value, let id = recording.conflict?.id else { return }
                // SwiftUI may dismiss the alert before invoking its action.
                DispatchQueue.main.async { recording.dismissConflict(id) }
            })
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 30) {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Filter Shortcuts…", text: $filter).textFieldStyle(.plain)
                        .accessibilityIdentifier("fugue-shortcuts-filter")
                    if !filter.isEmpty {
                        Button {
                            filter = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain).accessibilityLabel("Clear shortcut filter")
                    }
                }.padding(.horizontal, 10).frame(height: 28)
                    // Build 1853: a light field (the theme's raised surface) with a 1 pt rule.
                    .background(ink.field ?? Color(nsColor: .textBackgroundColor), in: Capsule())
                    .overlay(Capsule().strokeBorder(.primary.opacity(0.14), lineWidth: 1))
                Text(
                    "A shortcut recorded here takes priority over file-based configuration. Search for a key, such as cmd+k, to see everything bound to it. The first result is the one the key performs."
                )
                .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 10)
            }
            if filtered.isEmpty && modeSections.isEmpty { Text("No matching shortcuts").foregroundStyle(.secondary) }
            if controller.configurationLoading {
                Text("Loading configuration…").font(.caption).foregroundStyle(.secondary)
            }
            if let error = controller.configurationError {
                Text(error).font(.caption).foregroundStyle(.red).accessibilityIdentifier("fugue-shortcuts-config-error")
            }
            if !controller.configurationDiagnostics.isEmpty {
                DisclosureGroup(
                    "\(controller.configurationDiagnostics.count) configuration message\(controller.configurationDiagnostics.count==1 ? "":"s")"
                ) {
                    ForEach(Array(controller.configurationDiagnostics.enumerated()), id: \.offset) { _, diagnostic in
                        Text(diagnostic.source + ": " + diagnostic.message).font(.caption).foregroundStyle(
                            diagnostic.severity == "error" ? Color.red : Color.secondary
                        ).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }.accessibilityIdentifier("fugue-shortcuts-config-messages")
            }
            if !controller.activeModeNames.isEmpty {
                Text("Mode: " + controller.activeModeNames.joined(separator: " → ")).font(.caption).foregroundStyle(
                    .secondary)
            }
            ForEach(catalogSections, id: \.title) { section in
                VStack(alignment: .leading, spacing: 10) {
                    Text(L(section.title)).font(.system(size: 13, weight: .semibold)).padding(.horizontal, 10)
                        .accessibilityAddTraits(.isHeader)
                    VStack(spacing: 0) {
                        ForEach(Array(section.rows.enumerated()), id: \.offset) { index, row in
                            catalogRow(row)
                            if index + 1 < section.rows.count { SettingsCardRule() }
                        }
                    }.background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
                    if let detail = section.detail {
                        Text(L(detail)).settingsFootnote().padding(.horizontal, 10).padding(.top, -2)
                    }
                }
            }
            ForEach(modeSections) { mode in
                VStack(alignment: .leading, spacing: 8) {
                    Text(mode.name).font(.system(size: 13, weight: .semibold)).padding(.horizontal, 10)
                    Text(
                        L(
                            mode.exclusive
                                ? "Exclusive. Keys this mode doesn’t bind are ignored while it’s active."
                                : "Keys this mode doesn’t bind do what they do outside it.")
                    )
                    .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 10)
                    VStack(spacing: 0) {
                        ForEach(mode.rows) { row in
                            HStack(alignment: .top, spacing: 8) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(L(row.title))
                                    Text(row.source).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
                                    ForEach(Array(row.warnings.enumerated()), id: \.offset) { _, warning in
                                        Text(warning.message).font(.caption2).foregroundStyle(.orange)
                                    }
                                }
                                Spacer(minLength: 8)
                                Text(row.keys.map(\.label).joined(separator: "  "))
                                    .font(.system(size: 12, weight: .medium)).padding(.horizontal, 8).frame(
                                        minHeight: 24
                                    )
                                    .background(Color.primary.opacity(0.10), in: RoundedRectangle(cornerRadius: 5))
                            }.padding(.horizontal, 10).padding(.vertical, 8)
                                .accessibilityElement(children: .combine).accessibilityIdentifier(
                                    "fugue-shortcut-mode-binding-" + row.id)
                            if row.id != mode.rows.last?.id { Divider().padding(.horizontal, 10) }
                        }
                    }.background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
                    if !mode.blocked.isEmpty {
                        Text("These keys do nothing while the mode is active. Your configuration file blocks them.")
                            .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 10)
                        Text(mode.blocked.map { $0.map(\.label).joined(separator: "  ") }.joined(separator: ", "))
                            .font(.system(size: 12, weight: .medium)).padding(.horizontal, 10)
                            .accessibilityIdentifier("fugue-shortcut-mode-blocked-" + mode.name)
                    }
                }.accessibilityElement(children: .contain).accessibilityIdentifier("fugue-shortcut-mode-" + mode.name)
            }
        }.id("shortcuts")
            .onChange(of: filter) { _, _ in recording.cancel() }
            .onChange(of: controller.revision) { _, _ in recording.cancel() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                recording.cancel()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
                recording.cancelCapture()
            }
            .onDisappear { recording.cancel() }
            .alert(conflictTitle, isPresented: showingConflict, presenting: recording.conflict) { proposal in
                let title = controller.actions.first { $0.id == proposal.target.action }?.title ?? "this action"
                Button("Use for " + title) { recording.confirm(proposal, controller: controller, isValid: isValid()) }
                    .accessibilityIdentifier("fugue-shortcut-conflict-use")
                Button("Cancel", role: .cancel) { recording.cancel() }.accessibilityIdentifier(
                    "fugue-shortcut-conflict-cancel")
            } message: { proposal in
                let title = controller.actions.first { $0.id == proposal.target.action }?.title ?? "this action"
                Text("Use it for \(title) instead?")
            }
    }
}

private struct ShortcutSettingsRow: View {
    let action: ShortcutAction
    @ObservedObject var controller: ShortcutController
    @ObservedObject var recording: ShortcutRecordingSession
    let isValid: () -> Bool
    var detail: String? = nil
    @State private var hovered = false
    private var bindings: [[ShortcutStroke]] {
        if let proposal = recording.conflict, proposal.target.action == action.id { return proposal.proposed }
        return controller.bindings(for: action.id)
    }
    private var target: ShortcutRecordingSession.Target? {
        recording.target.flatMap { $0.action == action.id ? $0 : nil }
    }
    private func begin(_ index: Int?) {
        guard isValid() else { return }
        recording.begin(action: action.id, index: index, controller: controller)
    }
    private func label(_ sequence: [ShortcutStroke]) -> String { sequence.map(\.label).joined(separator: "  ") }
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 8) {
                if let detail {
                    Text(detail).font(detail.hasPrefix("index:") ? .system(size: 12, design: .monospaced) : .body)
                        .foregroundStyle(detail.hasPrefix("index:") ? .secondary : .primary)
                        .lineLimit(1).frame(height: 24).padding(.leading, 14)
                } else {
                    Text(L(action.title)).lineLimit(1).frame(height: 24)
                }
                Spacer(minLength: 8)
                Button {
                    begin(nil)
                } label: {
                    Image(systemName: "plus.circle.fill").font(.system(size: 13)).foregroundStyle(.secondary)
                }
                .buttonStyle(.plain).frame(width: 16, height: 24)
                .opacity((hovered || target != nil) && !bindings.isEmpty ? 1 : 0)
                .allowsHitTesting((hovered || target != nil) && !bindings.isEmpty)
                .accessibilityHidden(!(hovered || target != nil) || bindings.isEmpty)
                .disabled(
                    (controller.preferences.overrides.first { $0.action == action.id }?.bindings.count ?? 0) >= 16
                        || !controller.canRecord(action.id)
                )
                .accessibilityLabel("Add a shortcut for " + action.title).accessibilityIdentifier(
                    "fugue-shortcut-add-" + action.id)
                VStack(spacing: 4) {
                    if bindings.isEmpty, target == nil {
                        if controller.canRecord(action.id) {
                            bindingButton([], index: nil)
                        } else {
                            Text("Bindable only with arguments, from your configuration file").font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    ForEach(Array(bindings.enumerated()), id: \.offset) { index, sequence in
                        if let target, target.index == index {
                            recorder(target)
                        } else {
                            bindingButton(sequence, index: index)
                        }
                    }
                    if let target, target.index == nil { recorder(target) }
                }.frame(width: 160)
            }
            ForEach(Array(bindings.enumerated()), id: \.offset) { _, keys in
                ForEach(Array(controller.bindingWarnings(for: action.id, keys: keys).enumerated()), id: \.offset) {
                    _, warning in
                    Text(warning.message).font(.caption2).foregroundStyle(.orange).textSelection(.enabled)
                        .accessibilityIdentifier("fugue-shortcut-argument-warning-" + action.id)
                }
            }
            ForEach(Array(controller.actionWarnings(for: action.id).enumerated()), id: \.offset) { _, warning in
                Text(warning.message).font(.caption2).foregroundStyle(.orange).textSelection(.enabled)
            }
        }.padding(.horizontal, 10).padding(.vertical, 7)
            .onHover { hovered = $0 }
            .contextMenu { contextActions(index: bindings.isEmpty ? nil : 0) }
    }
    @ViewBuilder private func contextActions(index: Int?) -> some View {
        Button("Change Shortcut…") { begin(index) }.disabled(!controller.canRecord(action.id))
        if controller.isCustomized(action.id) { Text(controller.resetExplanation(for: action.id)) }
        Divider()
        Button("Add Shortcut…") { begin(nil) }.disabled(
            (controller.preferences.overrides.first { $0.action == action.id }?.bindings.count ?? 0) >= 16
                || !controller.canRecord(action.id))
        if controller.isCustomized(action.id) {
            Divider()
            Button("Reset to Default") {
                if isValid() {
                    recording.cancel()
                    controller.set(nil, for: action.id)
                }
            }
            .help(controller.resetExplanation(for: action.id))
            .accessibilityIdentifier("fugue-shortcut-reset-" + action.id)
        }
    }
    private func bindingButton(_ sequence: [ShortcutStroke], index: Int?) -> some View {
        Button {
            begin(index)
        } label: {
            // Build 1853 sets the keys in 13 pt medium with a little air between the glyphs.
            Text(sequence.isEmpty ? L("Record Shortcut") : label(sequence))
                .font(.system(size: sequence.isEmpty ? 12 : 13, weight: sequence.isEmpty ? .regular : .medium))
                .kerning(sequence.isEmpty ? 0 : 1.5)
                .foregroundStyle(sequence.isEmpty ? .secondary : .primary)
                .frame(maxWidth: .infinity).frame(height: 24)
                .background(
                    Color.primary.opacity(sequence.isEmpty ? 0.055 : 0.10), in: RoundedRectangle(cornerRadius: 5)
                )
                .contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(!controller.canRecord(action.id))
            .help(sequence.isEmpty ? "Click to record a shortcut." : "Click to record a different shortcut.")
            .accessibilityLabel(
                (sequence.isEmpty ? "Record a shortcut for " : "Change the shortcut for ") + action.title
            )
            .accessibilityValue(sequence.isEmpty ? "" : label(sequence))
            .accessibilityIdentifier("fugue-shortcut-" + action.id + ((index ?? 0) == 0 ? "" : "-\(index!)"))
            .contextMenu { contextActions(index: index) }
    }
    private func recorder(_ target: ShortcutRecordingSession.Target) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 3) {
                ShortcutCaptureView(
                    label: "Type Shortcut…", isCurrent: { recording.target?.id == target.id && isValid() },
                    receive: { event in
                        guard recording.target?.id == target.id else { return }
                        recording.receive(event, controller: controller, isValid: isValid())
                    }, cancel: { if recording.target?.id == target.id { recording.cancel() } })
                if target.index != nil {
                    Button {
                        recording.cancel()
                    } label: {
                        Image(systemName: "arrow.uturn.backward.circle.fill").foregroundStyle(.orange)
                    }
                    .buttonStyle(.plain).accessibilityLabel("Cancel Recording").accessibilityIdentifier(
                        "fugue-shortcut-cancel")
                    Button {
                        recording.remove(controller: controller, isValid: isValid())
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain).accessibilityLabel(
                        "Remove " + label(target.bindings[target.index!]) + " from " + action.title
                    )
                    .accessibilityIdentifier("fugue-shortcut-remove")
                } else {
                    Button {
                        recording.cancel()
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain).accessibilityLabel("Stop Recording").accessibilityIdentifier(
                        "fugue-shortcut-cancel")
                }
            }.padding(.horizontal, 6).frame(height: 24)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 5))
                .overlay(
                    RoundedRectangle(cornerRadius: 5).strokeBorder(Color.accentColor.opacity(0.65), lineWidth: 3)
                        .padding(-2))
            if let message = recording.message {
                Text(message).font(.caption2).foregroundStyle(.secondary).accessibilityIdentifier(
                    "fugue-shortcut-recording-hint")
            }
        }.id(target.id)
    }
}

private struct ShortcutCaptureView: NSViewRepresentable {
    let label: String
    let isCurrent: () -> Bool
    let receive: (NSEvent) -> Void
    let cancel: () -> Void
    func makeNSView(context: Context) -> Capture {
        let view = Capture()
        configure(view)
        return view
    }
    func updateNSView(_ view: Capture, context: Context) { configure(view) }
    private func configure(_ view: Capture) {
        view.receive = receive
        view.isCurrent = isCurrent
        view.cancel = cancel
        view.label = label
        view.setAccessibilityValue(label)
        view.needsDisplay = true
    }
    static func dismantleNSView(_ view: Capture, coordinator: ()) {
        view.receive = nil
        view.cancel = nil
        view.isCurrent = { false }
        if view.window?.firstResponder === view { view.window?.makeFirstResponder(nil) }
    }
    final class Capture: NSView, ShortcutRecordingClient {
        var receive: ((NSEvent) -> Void)?
        var cancel: (() -> Void)?
        var isCurrent: () -> Bool = { false }
        var label = "Type Shortcut…"
        override init(frame: NSRect) {
            super.init(frame: frame)
            setAccessibilityElement(true)
            setAccessibilityRole(.textField)
            setAccessibilityLabel("Record shortcut")
            setAccessibilityIdentifier("fugue-shortcut-recorder")
        }
        required init?(coder: NSCoder) { return nil }
        override func accessibilityValue() -> Any? { label }
        override var acceptsFirstResponder: Bool { true }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isCurrent(), let window = self.window else { return }
                window.makeFirstResponder(self)
            }
        }
        override func resignFirstResponder() -> Bool {
            let result = super.resignFirstResponder()
            if result {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.window?.firstResponder !== self else { return }
                    self.cancel?()
                }
            }
            return result
        }
        func recordShortcutEvent(_ event: NSEvent) {
            guard isCurrent() else { return }
            receive?(event)
            if !isCurrent(), window?.firstResponder === self { window?.makeFirstResponder(nil) }
        }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard isCurrent() else { return false }
            recordShortcutEvent(event)
            return true
        }
        override func keyDown(with event: NSEvent) { recordShortcutEvent(event) }
        override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(self) }
        override func draw(_ dirtyRect: NSRect) {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.placeholderTextColor
            ]
            let size = (label as NSString).size(withAttributes: attrs)
            (label as NSString).draw(at: NSPoint(x: 1, y: (bounds.height - size.height) / 2), withAttributes: attrs)
        }
    }
}

/// One live configuration store backs this source-style titlebar menu.
struct ShortcutConfigurationToolbar: View {
    @ObservedObject var controller: ShortcutController
    let isValid: () -> Bool
    @State private var showingReset = false
    var body: some View {
        Menu {
            Text(
                controller.guiChangeCount == 0
                    ? "No GUI Overrides Yet"
                    : "\(controller.guiChangeCount) GUI Override\(controller.guiChangeCount==1 ? "":"s")")
            Divider()
            Button("Copy Configuration File Path") { if isValid() { controller.copyConfigurationPath() } }
                .disabled(controller.configurationURL == nil).accessibilityIdentifier("fugue-shortcuts-copy-path")
            Button("Copy Shortcuts as Lua") { if isValid() { controller.copyLua() } }
                .disabled(controller.guiChangeCount == 0).accessibilityIdentifier("fugue-shortcuts-copy-lua")
            Divider()
            Button("Reset All…") { if isValid() { showingReset = true } }
                .disabled(controller.guiChangeCount == 0)
                .accessibilityIdentifier("fugue-shortcuts-reset-all")
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 15, weight: .semibold)).frame(width: 36, height: 36)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden)
        .background(Color.primary.opacity(0.035), in: Circle())
        .accessibilityLabel("Configuration").accessibilityIdentifier("fugue-shortcuts-configuration")
        .help("Copy the configuration path, export recorded shortcuts as Lua, or reset them")
        .alert("Reset all shortcuts recorded here?", isPresented: $showingReset) {
            Button("Cancel", role: .cancel) {}
            Button("Reset All", role: .destructive) { if isValid() { controller.resetAll() } }
                .accessibilityIdentifier("fugue-shortcuts-reset-confirm")
        } message: {
            Text(
                "Every shortcut you recorded or removed in this app goes back to its default. Shortcuts from your configuration file are not affected."
            )
        }
    }
}
