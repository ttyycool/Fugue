import AppKit
import SwiftUI

// The server settings are drawn with the Terminal app's own Settings building blocks, from
// FugueSettingsUI: the same cards, sections, rows, switch and capsule buttons, so Deck's Settings
// and the menu bar helper's Server Settings look exactly like the Terminal's. The `SS…` names are
// kept for the kit's pages; they are the shared types.
@_exported import FugueSettingsUI

typealias SSCard<Content: View> = SettingsCard<Content>
typealias SSCardSection<Content: View, Accessory: View> = SettingsCardSection<Content, Accessory>
typealias SSCardRow<Content: View> = SettingsCardRow<Content>
typealias SSCardRule = SettingsCardRule
typealias SSToggleRow = SettingsToggleRow
typealias SSCapsuleButtonStyle = SettingsCapsuleButtonStyle
typealias SSSwitchToggleStyle = SettingsSwitchToggleStyle
typealias SSSectionHeader = SettingsSectionHeader
typealias SSLabel = SettingsLabel

extension View {
    func ssDetail() -> some View { settingsDetail() }
    func ssFootnote() -> some View { settingsFootnote() }
}

extension SettingsLocalizer {
    /// The server settings' language (`SL()`).
    public static let serverSettings = SettingsLocalizer { SL($0) }
}

/// A labelled field row inside a card: the label on the left, the control on the right.
struct SSFieldRow<Control: View>: View {
    let title: String
    var subtitle: String? = nil
    @ViewBuilder let control: () -> Control
    var body: some View {
        SSCardRow {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(SL(title))
                    if let subtitle { Text(SL(subtitle)).ssDetail().fixedSize(horizontal: false, vertical: true) }
                }
                Spacer(minLength: 8)
                control()
            }
        }
    }
}

/// A status dot and a line, as the Terminal's Web Shell and relay rows show them.
struct SSStatusLine: View {
    let color: Color
    let text: String
    var identifier: String? = nil
    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(identifier ?? "")
    }
}

/// An error under a card, in red and selectable.
struct SSErrorText: View {
    let text: String?
    var body: some View {
        if let text, !text.isEmpty {
            Label(text, systemImage: "exclamationmark.circle.fill")
                .font(.system(size: 11)).foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                .padding(.horizontal, 10)
        }
    }
}

/// A secure field with a button that shows what it holds.
struct SSRevealableSecureField: View {
    @Binding var text: String
    let prompt: String
    let identifier: String
    var width: CGFloat = 260
    @State private var revealed = false

    var body: some View {
        HStack(spacing: 4) {
            Group {
                if revealed {
                    TextField("", text: $text, prompt: Text(prompt))
                } else {
                    SecureField("", text: $text, prompt: Text(prompt))
                }
            }
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 12, design: .monospaced))
            .accessibilityIdentifier(identifier)
            Button { revealed.toggle() } label: { Image(systemName: revealed ? "eye.slash" : "eye") }
                .buttonStyle(.borderless)
                .help(SL(revealed ? "Hide Token" : "Show Token"))
                .accessibilityIdentifier(identifier + "-reveal")
        }
        .frame(width: width)
    }
}

/// A QR code on white, as the Terminal's Web Shell and pairing cards draw it.
struct SSQRCodeView: View {
    let text: String
    var side: CGFloat = 132
    var identifier: String = ""
    var body: some View {
        if let image = ServerSettingsQRCode.image(for: text, dimension: side) {
            Image(nsImage: image)
                .interpolation(.none)
                .resizable()
                .frame(width: side, height: side)
                .padding(8)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.14), lineWidth: 1))
                .accessibilityIdentifier(identifier)
        }
    }
}

func ssCopy(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}
