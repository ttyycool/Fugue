import AppKit
import SwiftUI

/// The squircle beside the Feishu bot's name in Settings › Integrations › Feishu: the bot's own
/// avatar when there is one, else a Feishu-styled mark. Drawn by the Terminal's Settings and by
/// the shared server settings (Fugue Agents, the menu bar helper) from this one view.
public struct SettingsFeishuMark: View {
    var size: CGFloat
    var avatar: NSImage?
    private var corner: CGFloat { size * 0.24 }

    public init(size: CGFloat = 32, avatar: NSImage? = nil) {
        self.size = size
        self.avatar = avatar
    }

    public var body: some View {
        Group {
            if let avatar {
                Image(nsImage: avatar)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
            } else {
                ZStack {
                    LinearGradient(
                        colors: [
                            Color(red: 0.00, green: 0.82, blue: 0.72),
                            Color(red: 0.14, green: 0.48, blue: 0.98)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    Image(systemName: "paperplane.fill")
                        .font(.system(size: size * 0.44, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
    }
}

/// A row of a Settings card the way the Integrations page lays its rows out: the title with a
/// secondary line under it on the left, a control at the trailing edge, 10 pt around.
public struct SettingsDetailRow<Control: View>: View {
    @Environment(\.locale) private var interfaceLocale
    @Environment(\.settingsLocalizer) private var localize
    let title: String
    let subtitle: String?
    var warning: String?
    var spacing: CGFloat
    var dimmed: Bool
    @ViewBuilder let control: () -> Control

    public init(title: String, subtitle: String? = nil, warning: String? = nil, spacing: CGFloat = 12, dimmed: Bool = false,
                @ViewBuilder control: @escaping () -> Control) {
        self.title = title
        self.subtitle = subtitle
        self.warning = warning
        self.spacing = spacing
        self.dimmed = dimmed
        self.control = control
    }

    public var body: some View {
        HStack(spacing: spacing) {
            VStack(alignment: .leading, spacing: 2) {
                Text(localize(title))
                if let subtitle {
                    Text(localize(subtitle))
                        .settingsDetail()
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let warning {
                    Text(localize(warning))
                        .settingsDetail()
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            control()
        }
        .padding(10)
        .opacity(dimmed ? 0.5 : 1)
    }
}

/// `SettingsDetailRow` with the Settings switch as its control.
public struct SettingsDetailSwitchRow: View {
    @Environment(\.settingsLocalizer) private var localize
    let title: String
    let subtitle: String?
    var warning: String?
    @Binding var isOn: Bool
    let identifier: String
    var disabled: Bool
    var dimmed: Bool

    public init(title: String, subtitle: String? = nil, warning: String? = nil, isOn: Binding<Bool>, identifier: String,
                disabled: Bool = false, dimmed: Bool = false) {
        self.title = title
        self.subtitle = subtitle
        self.warning = warning
        _isOn = isOn
        self.identifier = identifier
        self.disabled = disabled
        self.dimmed = dimmed
    }

    public var body: some View {
        SettingsDetailRow(title: title, subtitle: subtitle, warning: warning, dimmed: dimmed) {
            Toggle(localize(title), isOn: $isOn)
                .labelsHidden()
                .toggleStyle(SettingsSwitchToggleStyle())
                .controlSize(.mini)
                .disabled(disabled)
                .accessibilityIdentifier(identifier)
        }
    }
}

/// A status dot and its label, as section headings and rows of the Integrations page show a
/// connection's state.
public struct SettingsStatusDot: View {
    let color: Color
    let text: String
    var spacing: CGFloat

    public init(color: Color, text: String, spacing: CGFloat = 6) {
        self.color = color
        self.text = text
        self.spacing = spacing
    }

    public var body: some View {
        HStack(spacing: spacing) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            Text(text)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
        }
    }
}

/// A QR code on white with a hairline, as every Settings card that shows one draws it.
public struct SettingsQRTile: View {
    let image: NSImage
    var side: CGFloat
    var padding: CGFloat

    public init(image: NSImage, side: CGFloat = 136, padding: CGFloat = 7) {
        self.image = image
        self.side = side
        self.padding = padding
    }

    public var body: some View {
        Image(nsImage: image)
            .interpolation(.none)
            .resizable()
            .frame(width: side, height: side)
            .padding(padding)
            .background(Color.white, in: RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
            )
    }
}

/// A plain text field in the Settings pages' own box (the field colour, a hairline, 6 pt
/// corners), as the Feishu card's fields are drawn.
public struct SettingsBoxedField<Field: View>: View {
    @Environment(\.settingsInk) private var ink
    var cornerStyle: RoundedCornerStyle
    var stroke: Double
    @ViewBuilder let field: () -> Field

    public init(cornerStyle: RoundedCornerStyle = .continuous, stroke: Double = 0.16, @ViewBuilder field: @escaping () -> Field) {
        self.cornerStyle = cornerStyle
        self.stroke = stroke
        self.field = field
    }

    public var body: some View {
        field()
            .background(
                RoundedRectangle(cornerRadius: 6, style: cornerStyle)
                    .fill(ink.field ?? Color(nsColor: .textBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: cornerStyle)
                    .strokeBorder(Color.primary.opacity(stroke), lineWidth: 1)
            )
    }
}
