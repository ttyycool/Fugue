import AppKit
import SwiftUI

// Rows, labels and controls of the Settings pages laid out as native grouped forms, in the order,
// wording and tooltips of installed reference version 0.1.0 (1758), shared by every Fugue Settings window.

/// A row that pushes a settings subpage, drawn like a navigation link.
public struct SettingsNavigationRow: View {
    /// Redraws when the interface language changes (the localizer reads it outside SwiftUI).
    @Environment(\.locale) private var interfaceLocale
    @Environment(\.settingsLocalizer) private var localize
    let title: String
    let help: String
    let identifier: String
    let action: () -> Void
    public init(title: String, help: String, identifier: String, action: @escaping () -> Void) {
        self.title = title
        self.help = help
        self.identifier = identifier
        self.action = action
    }
    public var body: some View {
        Button(action: action) {
            HStack {
                Text(localize(title)).foregroundStyle(.primary)
                Spacer()
                Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(.tertiary)
            }.frame(minHeight: 18).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(localize(help))
        .accessibilityLabel(localize(title))
        .accessibilityIdentifier(identifier)
    }
}

/// Section titles are semibold like the grouped settings headings.
public struct SettingsSectionHeader: View {
    /// Redraws when the interface language changes (the localizer reads it outside SwiftUI).
    @Environment(\.locale) private var interfaceLocale
    @Environment(\.settingsLocalizer) private var localize
    let title: String
    public init(_ title: String) { self.title = title }
    public var body: some View { Text(localize(title)).font(.system(size: 13, weight: .semibold)).foregroundStyle(.primary).accessibilityAddTraits(.isHeader) }
}

/// Title with an optional secondary line, as the two-line switch rows.
public struct SettingsLabel: View {
    /// Redraws when the interface language changes (the localizer reads it outside SwiftUI).
    @Environment(\.locale) private var interfaceLocale
    @Environment(\.settingsLocalizer) private var localize
    let title: String
    var subtitle: String?
    public init(title: String, subtitle: String? = nil) {
        self.title = title
        self.subtitle = subtitle
    }
    public var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(localize(title))
            if let subtitle { Text(localize(subtitle)).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
        }
    }
}

/// Build 1853's Settings push buttons ("Choose...", "Import", "Add…"): a flat capsule,
/// 24 pt tall with 10 pt side insets, filled with the text colour at 5.5 % ((224,222,228)
/// on the (233,231,237) group in Lavender Postcard).
/// `compact`: a size smaller, for several on one line of a list.
public struct SettingsCapsuleButtonStyle: ButtonStyle {
    let compact: Bool
    public init(compact: Bool = false) { self.compact = compact }
    public func makeBody(configuration: Configuration) -> some View { CapsuleBody(configuration: configuration, compact: compact) }
    private struct CapsuleBody: View {
        let configuration: ButtonStyleConfiguration
        let compact: Bool
        @Environment(\.isEnabled) private var enabled
        var body: some View {
            configuration.label
                .font(.system(size: compact ? 12 : 13)).lineLimit(1)
                .padding(.horizontal, compact ? 8 : 10).frame(height: compact ? 22 : 24)
                .background(Capsule().fill(.primary.opacity(configuration.isPressed ? 0.11 : 0.055)))
                .opacity(enabled ? 1 : 0.45)
                .contentShape(Capsule())
        }
    }
}

/// A title and secondary line with a trailing control, laid out as Build 1853's two-line
/// rows: a plain row (6 pt insets, unlike a Toggle label's 10.5 pt), the subtitle in
/// `subtitleSize` pt `spacing` below the title. Terminal rows use 10 pt / 4 pt
/// (46 pt rows); Interface uses 11 pt / 2 pt (44 pt rows).
public struct SettingsSubtitledRow<Trailing: View>: View {
    /// Redraws when the interface language changes (the localizer reads it outside SwiftUI).
    @Environment(\.locale) private var interfaceLocale
    @Environment(\.settingsLocalizer) private var localize
    let title: String
    let subtitle: String
    var subtitleSize: CGFloat = 10
    var spacing: CGFloat = 4
    @ViewBuilder var trailing: Trailing
    public init(title: String, subtitle: String, subtitleSize: CGFloat = 10, spacing: CGFloat = 4,
                @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.subtitle = subtitle
        self.subtitleSize = subtitleSize
        self.spacing = spacing
        self.trailing = trailing()
    }
    public var body: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: spacing) {
                Text(localize(title))
                Text(localize(subtitle)).font(.system(size: subtitleSize)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            trailing
        }
        // A plain multi-line row gets 10 pt insets in a grouped form; these are 6 pt.
        .padding(.vertical, -4)
    }
}

/// Build 1853's number entry: one bordered field holding the value with a small stepper
/// tucked inside its trailing edge (font size: 63 × 23 pt, 6 pt corners).
public struct SettingsStepperField: View {
    let label: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double = 1
    var width: CGFloat = 63
    var fractionDigits: ClosedRange<Int> = 0...0
    var identifier: String = ""
    @Environment(\.settingsInk) private var ink
    public init(label: String, value: Binding<Double>, range: ClosedRange<Double>, step: Double = 1, width: CGFloat = 63,
                fractionDigits: ClosedRange<Int> = 0...0, identifier: String = "") {
        self.label = label
        _value = value
        self.range = range
        self.step = step
        self.width = width
        self.fractionDigits = fractionDigits
        self.identifier = identifier
    }
    public var body: some View {
        HStack(spacing: 0) {
            TextField(label, value: Binding(get: { value }, set: { value = min(max($0, range.lowerBound), range.upperBound) }),
                      format: .number.grouping(.never).precision(.fractionLength(fractionDigits)))
                .textFieldStyle(.plain).multilineTextAlignment(.trailing).labelsHidden()
                .accessibilityLabel(label).accessibilityIdentifier(identifier)
                .padding(.leading, 6).padding(.trailing, 8)
            Stepper(label, value: $value, in: range, step: step).labelsHidden().controlSize(.mini)
        }
        .padding(.trailing, 1)
        .frame(width: width, height: 23)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(ink.field ?? Color(nsColor: .textBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(.primary.opacity(0.21), lineWidth: 1))
    }
}
