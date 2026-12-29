import AppKit
import SwiftUI

/// The colours a Settings sidebar is drawn in. With Tint with theme (Terminal only) Build 1853 tints
/// the sidebar with the theme: background (247,244,251) and foreground (63,55,77) text in Lavender
/// Postcard; otherwise it uses the system's sidebar colours.
public struct SettingsSidebarTint {
    public var foreground: Color
    public var background: Color
    public var secondary: Color
    public init(foreground: Color, background: Color, secondary: Color) {
        self.foreground = foreground
        self.background = background
        self.secondary = secondary
    }
}

/// One page in a Settings sidebar: its icon is the page's art when there is some (`art`, given
/// the appearance), else its SF Symbol on a gradient tile.
public struct SettingsSidebarItem {
    public var id: String
    public var title: String
    public var symbol: String
    public var gradient: [Color]
    public var art: ((_ dark: Bool) -> NSImage?)?

    /// The Terminal's tile colours for pages without art.
    public static let defaultGradient = [Color(red: 0.35, green: 0.56, blue: 0.99), Color(red: 0.22, green: 0.36, blue: 0.90)]

    public init(id: String, title: String, symbol: String, gradient: [Color] = SettingsSidebarItem.defaultGradient,
                art: ((_ dark: Bool) -> NSImage?)? = nil) {
        self.id = id
        self.title = title
        self.symbol = symbol
        self.gradient = gradient
        self.art = art
    }
}

/// The sidebar of every Fugue Settings window: a search capsule under the toolbar, then the pages
/// in groups. While searching, an "All Settings" row (the results) comes first and only the pages
/// with results are listed (`groups` holds nil for that row). `header` goes between the search
/// field and the pages (Deck's server picker).
public struct SettingsSidebar<Page: Hashable, Header: View>: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.settingsLocalizer) private var localize
    @FocusState private var searchFocused: Bool
    @Binding var query: String
    let searching: Bool
    let searchFocusRevision: UInt64
    let groups: [[Page?]]
    let item: (Page) -> SettingsSidebarItem
    let isSelected: (Page) -> Bool
    let searchSelected: Bool
    let select: (Page) -> Void
    let showResults: () -> Void
    let allSettingsLabel: Text
    let tint: SettingsSidebarTint?
    let identifierPrefix: String
    let header: Header?

    public init(query: Binding<String>, searching: Bool, searchFocusRevision: UInt64, groups: [[Page?]],
                item: @escaping (Page) -> SettingsSidebarItem, isSelected: @escaping (Page) -> Bool, searchSelected: Bool,
                select: @escaping (Page) -> Void, showResults: @escaping () -> Void, allSettingsLabel: Text,
                tint: SettingsSidebarTint? = nil, identifierPrefix: String = "fugue-settings", @ViewBuilder header: () -> Header) {
        _query = query
        self.searching = searching
        self.searchFocusRevision = searchFocusRevision
        self.groups = groups
        self.item = item
        self.isSelected = isSelected
        self.searchSelected = searchSelected
        self.select = select
        self.showResults = showResults
        self.allSettingsLabel = allSettingsLabel
        self.tint = tint
        self.identifierPrefix = identifierPrefix
        // No header adds nothing to the layout, not even the stack's spacing.
        self.header = Header.self == EmptyView.self ? nil : header()
    }

    private var tinted: Bool { tint != nil }

    public var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(
                    tint.map { AnyShapeStyle($0.secondary) } ?? AnyShapeStyle(.secondary))
                TextField(
                    localize("Search Settings"), text: $query,
                    prompt: Text(localize("Search Settings")).foregroundStyle(
                        tint.map { AnyShapeStyle($0.secondary) } ?? AnyShapeStyle(.tertiary))
                ).textFieldStyle(.plain)
                    .focused($searchFocused)
                    .onChange(of: searchFocusRevision) { _, _ in searchFocused = true }
                    .accessibilityIdentifier(identifierPrefix + "-search")
                if searching {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(
                            tint.map { AnyShapeStyle($0.secondary) } ?? AnyShapeStyle(.secondary))
                    }
                    .buttonStyle(.plain).accessibilityLabel(localize("Clear search")).accessibilityIdentifier(
                        identifierPrefix + "-search-clear")
                }
            }.font(.system(size: 13)).padding(.horizontal, 10).frame(height: 28)
                .background(.primary.opacity(tinted ? 0.08 : 0.065), in: Capsule()).padding(.horizontal, 10).padding(
                    .top, 56)
            if let header { header }
            List {
                // Sections with no visible page are left out so they add no gap.
                ForEach(groups, id: \.self) { group in
                    Section {
                        ForEach(group, id: \.self) { page in
                            if let page { categoryRow(page) } else { allSettings }
                        }
                    }
                }
            }.listStyle(.sidebar).scrollContentBackground(.hidden)
                .accessibilityLabel(localize("Settings categories"))
        }.ignoresSafeArea()
            .foregroundStyle(tint.map { AnyShapeStyle($0.foreground) } ?? AnyShapeStyle(.primary))
            .background { if let tint { tint.background.ignoresSafeArea() } }
    }

    private var allSettings: some View {
        let selected = searchSelected
        return Button {
            if !selected { showResults() }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").font(.system(size: 11, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 20, height: 20)
                    .background(
                        LinearGradient(
                            colors: [
                                Color(red: 0.36, green: 0.66, blue: 1), Color(red: 0.16, green: 0.45, blue: 0.96)
                            ], startPoint: .top, endPoint: .bottom),
                        in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                allSettingsLabel.font(.system(size: 13, weight: selected ? .semibold : .regular))
                Spacer()
            }.frame(height: 24).padding(.horizontal, 2).contentShape(Rectangle())
                .background(
                    RoundedRectangle(cornerRadius: 8).fill(
                        selected ? AnyShapeStyle(.primary.opacity(tinted ? 0.05 : 0.045)) : AnyShapeStyle(Color.clear)
                    ).padding(-4))
        }.buttonStyle(.plain).listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            .listRowBackground(Color.clear)
            .accessibilityLabel(localize("All Settings")).accessibilityIdentifier(identifierPrefix + "-page-search")
            .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func categoryRow(_ page: Page) -> some View {
        let model = item(page)
        let selected = isSelected(page)
        return Button {
            select(page)
        } label: {
            HStack(spacing: 8) {
                if let image = model.art?(scheme == .dark) {
                    Image(nsImage: image).resizable().frame(width: 20, height: 20)
                } else {
                    Image(systemName: model.symbol)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 20, height: 20)
                        .background(
                            LinearGradient(colors: model.gradient, startPoint: .top, endPoint: .bottom),
                            in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                Text(localize(model.title)).font(.system(size: 13, weight: selected ? .semibold : .regular))
                Spacer()
            }.frame(height: 24).padding(.horizontal, 2).contentShape(Rectangle())
                .background(
                    RoundedRectangle(cornerRadius: 8).fill(
                        selected ? AnyShapeStyle(.primary.opacity(tinted ? 0.05 : 0.045)) : AnyShapeStyle(Color.clear)
                    ).padding(-4))
        }.buttonStyle(.plain).listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            .listRowBackground(Color.clear)
            .accessibilityLabel(localize(model.title)).accessibilityIdentifier(identifierPrefix + "-page-" + model.id)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

extension SettingsSidebar where Header == EmptyView {
    public init(query: Binding<String>, searching: Bool, searchFocusRevision: UInt64, groups: [[Page?]],
                item: @escaping (Page) -> SettingsSidebarItem, isSelected: @escaping (Page) -> Bool, searchSelected: Bool,
                select: @escaping (Page) -> Void, showResults: @escaping () -> Void, allSettingsLabel: Text,
                tint: SettingsSidebarTint? = nil, identifierPrefix: String = "fugue-settings") {
        self.init(query: query, searching: searching, searchFocusRevision: searchFocusRevision, groups: groups, item: item,
                  isSelected: isSelected, searchSelected: searchSelected, select: select, showResults: showResults,
                  allSettingsLabel: allSettingsLabel, tint: tint, identifierPrefix: identifierPrefix) { EmptyView() }
    }
}

/// One search result: where the setting is, what it is called and what it does.
public struct SettingsSearchResultRow: Identifiable {
    public var id: String
    public var breadcrumb: String
    public var title: String
    public var detail: String
    public init(id: String, breadcrumb: String, title: String, detail: String) {
        self.id = id
        self.breadcrumb = breadcrumb
        self.title = title
        self.detail = detail
    }
}

/// Build 1853's results page: "All Settings" with the count, then one card listing each setting's
/// breadcrumb, title and description; choosing one opens its page at that setting.
public struct SettingsSearchResults: View {
    @Environment(\.settingsLocalizer) private var localize
    let results: [SettingsSearchResultRow]
    let heading: Text
    let countText: String
    let emptyText: String
    let identifierPrefix: String
    let open: (String) -> Void

    public init(results: [SettingsSearchResultRow], heading: Text, countText: String, emptyText: String,
                identifierPrefix: String = "fugue-settings", open: @escaping (String) -> Void) {
        self.results = results
        self.heading = heading
        self.countText = countText
        self.emptyText = emptyText
        self.identifierPrefix = identifierPrefix
        self.open = open
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                heading.font(.system(size: 13, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Text(countText).font(.system(size: 11)).foregroundStyle(.secondary)
            }.padding(.horizontal, 10)
            if results.isEmpty {
                Text(emptyText).foregroundStyle(.secondary).padding(.horizontal, 10).padding(.vertical, 20)
            } else {
                SettingsCard {
                    ForEach(Array(results.enumerated()), id: \.element.id) { index, entry in
                        Button {
                            open(entry.id)
                        } label: {
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.breadcrumb).font(.system(size: 11)).foregroundStyle(.secondary)
                                    Text(entry.title)
                                    Text(entry.detail).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(
                                        horizontal: false, vertical: true)
                                }
                                Spacer(minLength: 8)
                                Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                            }.padding(.horizontal, 10).padding(.vertical, 7).contentShape(Rectangle())
                        }.buttonStyle(.plain).help(localize("Open the containing settings group"))
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier(identifierPrefix + "-result-" + entry.id)
                        if index + 1 < results.count { SettingsCardRule() }
                    }
                }
            }
        }.accessibilityElement(children: .contain).accessibilityIdentifier(identifierPrefix + "-results")
    }
}
