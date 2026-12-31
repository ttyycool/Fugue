import SwiftUI
import AppKit

// SettingsInk (theme colours for views drawing their own surfaces) is in FugueSettingsUI.

/// "Choose..." / "Add…" button that opens Build 1853's font chooser: a 288 × 372 pt
/// popover beside the button with a search capsule, a Monospaced / All Fonts switch and
/// the family list, scrolled so the current family sits in the middle.
struct InstalledFontFamilyPicker: View {
    let label, identifier, prefix: String
    let selected: String?
    let choose: (String) -> Void
    @State private var presented = false
    @Environment(\.settingsInk) private var ink
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(L(label)) { presented = true }
            .buttonBorderShape(.capsule)
            .accessibilityIdentifier(identifier)
            .popover(isPresented: $presented, arrowEdge: .trailing) {
                FontFamilyChooser(prefix: prefix, selected: selected) { family in
                    presented = false
                    choose(family)
                }
                .environment(\.settingsInk, ink)
                .environment(\.colorScheme, scheme)
            }
    }
}

enum FontFamilyScope: Hashable { case monospaced, all }

struct FontFamilyChooser: View {
    /// Redraws when the interface language changes (`L()` reads it outside SwiftUI).
    @Environment(\.locale) private var interfaceLocale
    let prefix: String
    let selected: String?
    let choose: (String) -> Void
    @State private var query = ""
    @State private var scope = FontFamilyScope.monospaced
    @State private var highlighted: String?
    @FocusState private var searchFocused: Bool
    @Environment(\.settingsInk) private var ink

    static func families(scope: FontFamilyScope, query: String) -> [String] {
        let source = scope == .monospaced ? TerminalFontCatalog.monospacedFamilies : TerminalFontCatalog.families
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? source : source.filter { $0.localizedCaseInsensitiveContains(trimmed) }
    }

    private var families: [String] { Self.families(scope: scope, query: query) }

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(ink.secondary.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.secondary))
                TextField(L("Search fonts"), text: $query, prompt: Text(L("Search fonts")).foregroundStyle(ink.secondary.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.tertiary)))
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .onSubmit { if let family = highlighted ?? families.first { choose(family) } }
                    .onKeyPress(.downArrow) { move(1); return .handled }
                    .onKeyPress(.upArrow) { move(-1); return .handled }
                    .accessibilityIdentifier(prefix + "-search")
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain)
                        .foregroundStyle(ink.secondary.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.secondary))
                        .accessibilityLabel("Clear search")
                }
            }
            .font(.system(size: 13))
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(.primary.opacity(0.08), in: Capsule())
            FillSegmentedPicker(titles: ["Monospaced", "All Fonts"], selection: Binding(
                get: { scope == .monospaced ? 0 : 1 },
                set: { scope = $0 == 0 ? .monospaced : .all }
            )).frame(height: 22).accessibilityIdentifier(prefix + "-scope")
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(families, id: \.self) { family in
                            row(family).id(family)
                        }
                    }.padding(.top, 2)
                }
                .scrollIndicators(.automatic)
                .onAppear {
                    highlighted = selected.flatMap { families.contains($0) ? $0 : nil }
                    if let target = highlighted { proxy.scrollTo(target, anchor: .center) }
                    searchFocused = true
                }
                .onChange(of: query) { _, _ in highlighted = query.isEmpty ? selected : families.first; scrollToHighlight(proxy) }
                .onChange(of: scope) { _, _ in highlighted = query.isEmpty ? selected.flatMap { families.contains($0) ? $0 : nil } : families.first; scrollToHighlight(proxy) }
                .onChange(of: highlighted) { _, _ in if let target = highlighted { proxy.scrollTo(target) } }
            }
        }
        .padding(5)
        .frame(width: 288, height: 372)
        .background(ink.background ?? Color.clear)
    }

    private func scrollToHighlight(_ proxy: ScrollViewProxy) {
        guard let target = highlighted else { return }
        proxy.scrollTo(target, anchor: query.isEmpty ? .center : .top)
    }

    private func move(_ offset: Int) {
        let list = families
        guard !list.isEmpty else { return }
        guard let current = highlighted, let index = list.firstIndex(of: current) else { highlighted = list.first; return }
        highlighted = list[max(0, min(list.count - 1, index + offset))]
    }

    private func row(_ family: String) -> some View {
        let lit = family == highlighted
        return Button { choose(family) } label: {
            HStack(spacing: 6) {
                Text(family).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 4)
                if family == selected {
                    Image(systemName: "checkmark").font(.system(size: 13, weight: .medium))
                        .foregroundStyle(lit ? AnyShapeStyle(Color.white.opacity(0.5)) : AnyShapeStyle(.secondary))
                }
            }
            .font(.system(size: 13))
            .foregroundStyle(lit ? AnyShapeStyle(Color.white) : AnyShapeStyle(.primary))
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(lit ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.clear), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in if inside { highlighted = family } }
        .accessibilityLabel(family)
        .accessibilityAddTraits(family == selected ? .isSelected : [])
        .accessibilityIdentifier(prefix + "-family-" + family)
    }
}

/// A native segmented control whose segments share the full width, as the
/// Monospaced / All Fonts switch does.
struct FillSegmentedPicker: NSViewRepresentable {
    let titles: [String]
    @Binding var selection: Int
    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(labels: titles.map { L($0) }, trackingMode: .selectOne, target: context.coordinator, action: #selector(Coordinator.changed(_:)))
        control.segmentDistribution = .fillEqually
        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        control.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return control
    }
    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.parent = self
        if control.selectedSegment != selection { control.selectedSegment = selection }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    final class Coordinator: NSObject {
        var parent: FillSegmentedPicker
        init(_ parent: FillSegmentedPicker) { self.parent = parent }
        @objc func changed(_ sender: NSSegmentedControl) { parent.selection = sender.selectedSegment }
    }
}
