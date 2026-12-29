import AppKit
import SwiftUI

/// The "Pair Mobile Device" row of the Fugue Server menu bar icon's menu: the QR code a phone
/// scans with Open and Copy URL, or why a phone cannot reach this Mac with the fixes (allow LAN
/// access, set up a relay). Moved from the Terminal app's status menu.
public struct MobilePairingMenuRow: View {
    /// Nil while the server is not running.
    let pairing: MobilePairingState?
    let feishuLine: String?
    let onOpen: () -> Void
    let onCopy: () -> Void
    let onAllowLAN: () -> Void
    let onSetUpRelay: () -> Void
    @State private var copied = false

    public static let width: CGFloat = 268

    public init(pairing: MobilePairingState?, feishuLine: String?, onOpen: @escaping () -> Void, onCopy: @escaping () -> Void,
                onAllowLAN: @escaping () -> Void, onSetUpRelay: @escaping () -> Void) {
        self.pairing = pairing
        self.feishuLine = feishuLine
        self.onOpen = onOpen
        self.onCopy = onCopy
        self.onAllowLAN = onAllowLAN
        self.onSetUpRelay = onSetUpRelay
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let pairing, let url = pairing.url, let qr = ServerSettingsQRCode.image(for: url, scale: 6) {
                HStack(alignment: .center, spacing: 10) {
                    Image(nsImage: qr)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 58, height: 58)
                        .padding(4)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
                        .accessibilityIdentifier("fugue-helper-pairing-qr")
                    VStack(alignment: .leading, spacing: 4) {
                        title
                        caption(pairing)
                        HStack(spacing: 6) {
                            Button(SL("Open"), action: onOpen).buttonStyle(.bordered).controlSize(.mini)
                            Button(copied ? SL("Copied") : SL("Copy URL")) {
                                onCopy()
                                copied = true
                            }
                            .buttonStyle(.bordered).controlSize(.mini)
                            .accessibilityIdentifier("fugue-helper-pairing-copy")
                        }
                    }
                    Spacer(minLength: 0)
                }
            } else if let pairing {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "iphone.slash").font(.system(size: 14)).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 4) {
                        title
                        caption(pairing)
                        HStack(spacing: 6) {
                            if pairing.offersLANAccess {
                                Button(SL("Allow LAN"), action: onAllowLAN).buttonStyle(.bordered).controlSize(.mini)
                                    .accessibilityIdentifier("fugue-helper-pairing-allow-lan")
                            }
                            Button(SL("Set Up Relay…"), action: onSetUpRelay).buttonStyle(.bordered).controlSize(.mini)
                            Button(SL("Open"), action: onOpen).buttonStyle(.bordered).controlSize(.mini)
                                .help(SL("Open Fugue Mobile Web on this Mac"))
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 2)
            } else {
                HStack(spacing: 8) {
                    Image(systemName: "iphone.slash").font(.system(size: 14)).foregroundStyle(.secondary)
                    Text(SL("Start Fugue Server to enable Mobile Web")).font(.system(size: 11.5)).foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            }
            if let feishuLine, !feishuLine.isEmpty {
                HStack(spacing: 5) {
                    Image(systemName: "bubble.left.and.bubble.right").font(.system(size: 10)).foregroundStyle(.secondary)
                    Text(feishuLine).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
                }
                .accessibilityIdentifier("fugue-helper-feishu-line")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .frame(width: Self.width, alignment: .leading)
        .environment(\.locale, ServerSettingsLocalization.language.locale)
    }

    private var title: some View {
        Text(SL("Pair Mobile Device")).font(.system(size: 12, weight: .semibold)).foregroundStyle(.primary)
    }

    private func caption(_ pairing: MobilePairingState) -> some View {
        Text(pairing.caption).font(.system(size: 10.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("fugue-helper-pairing-caption")
    }
}
