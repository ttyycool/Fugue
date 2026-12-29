import AppKit
import SwiftUI

// Lists of things a Settings page manages (scheduled tasks, hosts) and the forms that edit one,
// drawn alike in every Fugue Settings window.

/// A small capsule label beside an item's name ("Enabled", "Paused", "Silent").
public struct SettingsBadge: View {
    public enum Tone: Sendable {
        case positive, neutral, warning, critical, info

        public var color: Color {
            switch self {
            case .positive: return .green
            case .neutral: return .secondary
            case .warning: return .orange
            case .critical: return .red
            case .info: return .blue
            }
        }

        var fill: Color {
            switch self {
            case .positive: return Color.green.opacity(0.12)
            case .neutral: return Color.primary.opacity(0.06)
            case .warning: return Color.orange.opacity(0.12)
            case .critical: return Color.red.opacity(0.12)
            case .info: return Color.blue.opacity(0.12)
            }
        }
    }

    let text: String
    let tone: Tone
    public init(_ text: String, tone: Tone) {
        self.text = text
        self.tone = tone
    }
    public var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(tone.color)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(tone.fill, in: Capsule())
    }
}

/// One item in a Settings list card: a status dot and the item's name (13 pt medium, one line,
/// the full name in its tooltip) with badges after it, detail lines under it (11 pt, secondary),
/// and the item's actions on a row of their own, capsule buttons from the leading edge and the
/// destructive one at the trailing edge, so every action keeps its whole title at any width.
public struct SettingsItemRow<Badges: View, Details: View, Actions: View, Trailing: View>: View {
    let name: String
    let dot: Color?
    let nameIdentifier: String
    @ViewBuilder let badges: () -> Badges
    @ViewBuilder let details: () -> Details
    @ViewBuilder let actions: () -> Actions
    @ViewBuilder let trailing: () -> Trailing

    public init(name: String, dot: Color? = nil, nameIdentifier: String = "",
                @ViewBuilder badges: @escaping () -> Badges, @ViewBuilder details: @escaping () -> Details,
                @ViewBuilder actions: @escaping () -> Actions, @ViewBuilder trailing: @escaping () -> Trailing) {
        self.name = name
        self.dot = dot
        self.nameIdentifier = nameIdentifier
        self.badges = badges
        self.details = details
        self.actions = actions
        self.trailing = trailing
    }

    public var body: some View {
        SettingsCardRow(vertical: 11) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .center, spacing: 6) {
                    if let dot {
                        Circle().fill(dot).frame(width: 7, height: 7)
                    }
                    Text(name)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(name)
                        .accessibilityIdentifier(nameIdentifier)
                        .layoutPriority(-1)
                    badges()
                    Spacer(minLength: 0)
                }
                VStack(alignment: .leading, spacing: 2) {
                    details()
                }
                .padding(.leading, dot == nil ? 0 : 13)
                .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 6) {
                    actions()
                    Spacer(minLength: 8)
                    trailing()
                }
                .padding(.leading, dot == nil ? 0 : 13)
                .padding(.top, 4)
            }
        }
    }
}

/// A titled group of an editor sheet: the title above, as Settings sections are titled, and its
/// rows in a card.
public struct SettingsFormSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content
    public init(title: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }
    public var body: some View {
        SettingsCardSection(title: title) {
            SettingsCard {
                VStack(alignment: .leading, spacing: 10, content: content)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 11)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

/// A row of an editor form: the label in a fixed column (13 pt, the text colour, as Settings rows
/// label their controls) and the control after it.
public struct SettingsFormRow<Content: View>: View {
    @Environment(\.locale) private var interfaceLocale
    @Environment(\.settingsLocalizer) private var localize
    let label: String
    var labelWidth: CGFloat = 120
    var alignment: VerticalAlignment = .center
    @ViewBuilder let content: () -> Content
    public init(label: String, labelWidth: CGFloat = 120, alignment: VerticalAlignment = .center,
                @ViewBuilder content: @escaping () -> Content) {
        self.label = label
        self.labelWidth = labelWidth
        self.alignment = alignment
        self.content = content
    }
    public var body: some View {
        HStack(alignment: alignment, spacing: 10) {
            Text(localize(label))
                .frame(width: labelWidth, alignment: .leading)
                .padding(.top, alignment == .top ? 4 : 0)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// The top of an editor sheet: its symbol on the Settings tile, the title and a secondary line.
public struct SettingsSheetHeader: View {
    let symbol: String
    let title: String
    let subtitle: String?
    public init(symbol: String, title: String, subtitle: String? = nil) {
        self.symbol = symbol
        self.title = title
        self.subtitle = subtitle
    }
    public var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(
                    LinearGradient(colors: SettingsSidebarItem.defaultGradient, startPoint: .top, endPoint: .bottom),
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .semibold)).accessibilityAddTraits(.isHeader)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle).settingsDetail()
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }
}
