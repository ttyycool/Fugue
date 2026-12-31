import SwiftUI
import AppKit

struct ThemeEditorView: View {
    @ObservedObject var model: WorkspaceModel
    @State private var draft: ThemeEditorDraft
    @State private var preview = true
    @State private var showsExtended = false
    @State private var invalidHex: Set<String> = []
    @State private var resetGeneration = 0
    @State private var saveError: String?
    @FocusState private var nameFocused: Bool
    let close: () -> Void
    init(model: WorkspaceModel, draft: ThemeEditorDraft, close: @escaping () -> Void) {
        self.model = model; _draft = State(initialValue: draft); self.close = close
    }
    private var validation: String? { saveError ?? (!invalidHex.isEmpty ? L("Use six-digit hex colors, for example #AABBCC.") : model.themeDraftValidation(draft)) }
    private var theme: TerminalTheme { TerminalTheme(dark: preview ? draft.dark : model.dark, theme: preview ? draft.theme : model.theme) }
    private func color(_ key: String, _ label: String, value: UInt32, compact: Bool = false) -> some View {
        ThemeEditorColorCard(label: label, key: key, value: Binding(get: { value }, set: { draft.setColor($0, for: key) }),
            compact: compact, token: draft.id.uuidString, cancelEditor: close, validity: { valid in
                if valid, invalidHex.contains(key) { invalidHex.remove(key) } else if !valid, !invalidHex.contains(key) { invalidHex.insert(key) }
            }, swap: { from in draft.swap(from, key) })
            .id(key + "-" + String(resetGeneration))
    }
    var body: some View {
        let palette = draft.theme.palette
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "paintpalette").font(.system(size: 25))
                TextField("Theme name", text: $draft.name).font(.system(size: 16, weight: .semibold))
                    .textFieldStyle(.roundedBorder).focused($nameFocused).accessibilityIdentifier("fugue-theme-editor-name")
                Spacer(minLength: 10)
                Label(draft.dark ? "Dark Theme" : "Light Theme", systemImage: draft.dark ? "moon.fill" : "sun.max.fill")
                    .font(.system(size: 10, weight: .semibold)).padding(7).background(.quaternary, in: Capsule())
            }.padding(20)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    HStack { Text("Colors").font(.headline); Spacer(); Toggle("Preview", isOn: $preview).toggleStyle(SettingsSwitchToggleStyle()).controlSize(.small).fixedSize() }
                    VStack(alignment: .leading, spacing: 16) {
                        Text("Terminal").font(.headline)
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 7), count: 6), spacing: 8) {
                            ForEach(ThemeEditorDraft.BaseRole.allCases) { role in color(role.rawValue, role.label, value: draft.baseColors[role]) }
                        }
                        ForEach(0..<2, id: \.self) { row in
                            Text(L(row == 0 ? "ANSI Standard" : "ANSI Bright")).font(.headline)
                            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 8), spacing: 8) {
                                ForEach(0..<8, id: \.self) { index in
                                    color("ansi-\(row * 8 + index)", ThemeEditorDraft.ansiNames[index], value: draft.ansi[row * 8 + index], compact: true)
                                }
                            }
                        }
                    }.padding(12).background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
                    VStack(spacing: 10) {
                        HStack {
                            Text("Extended Palette").font(.headline); Spacer()
                            Toggle("Extended Palette", isOn: Binding(get: { draft.extended }, set: { draft.setExtended($0) })).labelsHidden().toggleStyle(SettingsSwitchToggleStyle()).controlSize(.small)
                                .accessibilityIdentifier("fugue-theme-editor-extended")
                        }
                        if draft.extended {
                            VStack(spacing: 12) {
                                HStack {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text("Automatically regenerate palette")
                                        Text("Changes to base colors and ANSI colors update the extended palette.").font(.caption).foregroundStyle(theme.secondary)
                                    }
                                    Spacer()
                                    Toggle("Automatically regenerate palette", isOn: Binding(get: { draft.automatic }, set: { draft.setAutomatic($0) })).labelsHidden().toggleStyle(SettingsSwitchToggleStyle()).controlSize(.small)
                                        .accessibilityIdentifier("fugue-theme-editor-automatic")
                                }
                                Divider()
                                HStack {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text("Reverse palette")
                                        Text("Orders generated colors from the background to the text.").font(.caption).foregroundStyle(theme.secondary)
                                    }
                                    Spacer()
                                    Toggle("Reverse palette", isOn: Binding(get: { draft.harmonious }, set: { draft.setHarmonious($0) })).labelsHidden().toggleStyle(SettingsSwitchToggleStyle()).controlSize(.small)
                                        .accessibilityIdentifier("fugue-theme-editor-reverse")
                                }
                                if !draft.automatic { Button("Regenerate Palette") { draft.regenerate() }.accessibilityIdentifier("fugue-theme-editor-regenerate") }
                                HStack {
                                    if !draft.overrides.isEmpty { Button("Reset Overrides (\(draft.overrides.count))") { draft.resetOverrides() } }
                                    Spacer()
                                    Button(L(showsExtended ? "Hide extended palette" : "Show extended palette")) { showsExtended.toggle() }.accessibilityIdentifier("fugue-theme-editor-show-extended")
                                    Spacer()
                                }
                                if showsExtended {
                                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 5), count: 12), spacing: 10) {
                                        ForEach(16..<256, id: \.self) { index in color("extended-\(index)", "\(index)", value: palette[index], compact: true) }
                                    }
                                }
                            }.padding(12).background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
                        }
                    }
                }.padding(20)
            }
            Divider()
            HStack {
                Button("Revert…") { draft.revert(); invalidHex.removeAll(); saveError = nil; resetGeneration += 1 }.accessibilityIdentifier("fugue-theme-editor-revert").disabled(!draft.hasChanges)
                Spacer()
                if let validation { Text(validation).font(.caption).foregroundStyle(.red).lineLimit(2).frame(maxWidth: 230) }
                Button("Cancel", action: close).keyboardShortcut(.cancelAction).accessibilityIdentifier("fugue-theme-editor-cancel")
                Button("Save & Apply") {
                    do { _ = try model.saveThemeDraft(draft); close() } catch { saveError = error.localizedDescription }
                }.keyboardShortcut(.defaultAction).disabled(validation != nil || !invalidHex.isEmpty).accessibilityIdentifier("fugue-theme-editor-save")
            }.padding(16)
        }.frame(width: 614, height: 704).foregroundStyle(theme.foreground).background(theme.chrome)
            .environment(\.colorScheme, (preview ? draft.dark : model.dark) ? .dark : .light)
            .preferredColorScheme((preview ? draft.dark : model.dark) ? .dark : .light)
            .background(ThemeEditorKeyScope(cancel: close).frame(width: 0, height: 0))
            .onAppear { nameFocused = true }
            .onChange(of: draft.name) { _, _ in saveError = nil }
            .onChange(of: showsExtended) { _, shown in if !shown { invalidHex = invalidHex.filter { !$0.hasPrefix("extended-") } } }
            .onChange(of: draft.extended) { _, enabled in if !enabled { invalidHex = invalidHex.filter { !$0.hasPrefix("extended-") } } }
    }
}

private struct ThemeEditorColorCard: View {
    let label, key: String
    @Binding var value: UInt32
    let compact: Bool
    let token: String
    let cancelEditor: () -> Void
    let validity: (Bool) -> Void
    let swap: (String) -> Bool
    @State private var hex: String
    @State private var choose = false
    init(label: String, key: String, value: Binding<UInt32>, compact: Bool, token: String, cancelEditor: @escaping () -> Void,
         validity: @escaping (Bool) -> Void, swap: @escaping (String) -> Bool) {
        self.label = label; self.key = key; _value = value; self.compact = compact; self.token = token
        self.cancelEditor = cancelEditor; self.validity = validity; self.swap = swap; _hex = State(initialValue: ThemeHex.string(value.wrappedValue))
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(L(label)).font(.system(size: compact ? 10 : 11)).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.7)
            VStack(spacing: 0) {
                Rectangle().fill(Color(hex: value)).frame(height: compact ? 23 : 26)
                    .contentShape(Rectangle()).onTapGesture { choose = true }
                    .draggable("fugue-theme-color:" + token + ":" + key)
                    .dropDestination(for: String.self) { values, _ in
                        let prefix = "fugue-theme-color:" + token + ":"
                        guard values.count == 1, let text = values.first, text.hasPrefix(prefix) else { return false }
                        return swap(String(text.dropFirst(prefix.count)))
                    }
                    .popover(isPresented: $choose, attachmentAnchor: .rect(.bounds), arrowEdge: .top) {
                        ThemeChromaPicker(label: label, value: $value, cancelEditor: cancelEditor)
                    }
                    .accessibilityLabel("Choose color for " + label).accessibilityIdentifier("fugue-theme-editor-swatch-" + key).accessibilityAddTraits(.isButton)
                    .accessibilityAction { choose = true }
                TextField("Hex", text: $hex).font(.system(size: compact ? 9 : 10, design: .monospaced))
                    .textFieldStyle(.plain).multilineTextAlignment(.center).padding(.vertical, 5)
                    .background(Color(nsColor: .textBackgroundColor))
                    .accessibilityIdentifier("fugue-theme-editor-hex-" + key).accessibilityLabel("Hex value for " + label)
                    .help("Six-digit sRGB hex color, for example #AABBCC")
            }.clipShape(RoundedRectangle(cornerRadius: 5)).overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(ThemeHex.parse(hex) == nil ? Color.red : Color.primary.opacity(0.12)) }
        }.onChange(of: hex) { _, text in
            if let parsed = ThemeHex.parse(text) { validity(true); if value != parsed { value = parsed } }
            else { validity(false) }
        }.onChange(of: value) { _, color in hex = ThemeHex.string(color); validity(true) }
    }
}

struct ThemeEditorKeyScope: NSViewRepresentable {
    let cancel: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) { context.coordinator.configure(view: view, cancel: cancel) }
    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) { coordinator.remove() }
    final class Coordinator {
        private var monitor: Any?
        private weak var view: NSView?
        private var cancel: (() -> Void)?
        func configure(view: NSView, cancel: @escaping () -> Void) {
            self.view = view
            self.cancel = cancel
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.view?.window, event.window === window,
                      event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
                      event.charactersIgnoringModifiers?.lowercased() == "w" else { return event }
                self.cancel?()
                return nil
            }
        }
        func remove() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            view = nil
            cancel = nil
        }
        deinit { remove() }
    }
}
