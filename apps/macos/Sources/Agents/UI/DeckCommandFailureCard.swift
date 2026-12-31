import FugueServerSettingsKit
import SwiftUI

/// Over the message a registered command did not take: what went wrong, what its terminal said,
/// and the two ways on. Never the agent's usual command in its place.
struct DeckCommandFailureCard: View {
    let failure: DeckCommandFailure
    let palette: DeckPalette
    let onRetry: () -> Void
    /// nil for a command of another host: its settings are that machine's.
    let onOpenSettings: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(palette.red)
                .frame(width: 14, height: 16)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text("\(failure.name) 没有启动")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fg)
                    .fixedSize(horizontal: false, vertical: true)
                sentence(failure.problem.reason + (failure.heldMessage ? "消息没有发送，放回了输入框。" : ""))
                if let output = failure.output {
                    Text(output)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(palette.fg)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(palette.pillBg, in: RoundedRectangle(cornerRadius: 7))
                        .padding(.vertical, 4)
                }
                if !failure.problem.advice.isEmpty { sentence(failure.problem.advice) }
                HStack(spacing: 7) {
                    DeckCardButton(title: "重试", primary: true, palette: palette, action: onRetry)
                    if let onOpenSettings {
                        DeckCardButton(title: "打开设置…", palette: palette, action: onOpenSettings)
                    }
                }
                .padding(.top, 6)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.cardBg, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(palette.borderStrong, lineWidth: 1))
        .accessibilityElement(children: .contain)
    }

    private func sentence(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12.5))
            .foregroundStyle(palette.fgSecondary)
            .lineSpacing(3)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A button of a card over the composer or in the model picker.
struct DeckCardButton: View {
    let title: String
    var primary = false
    let palette: DeckPalette
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(primary ? palette.canvasBg : palette.fg)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 11)
                .frame(height: 26)
                .background(primary ? palette.fg.opacity(hovered ? 0.85 : 1) : (hovered ? palette.selectedBg : palette.pillBg),
                            in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(primary ? .clear : palette.border, lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
    }
}
