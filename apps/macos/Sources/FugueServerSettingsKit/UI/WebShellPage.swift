import AppKit
import FugueSettingsUI
import SwiftUI

/// Web Shell: the server's permanent link to its terminals from any browser (`webshell.*`), as
/// the Terminal app's Web Shell card shows it. The relay it goes through is set in Remote Hosts.
struct WebShellPage: View {
    @ObservedObject var store: ServerSettingsStore
    var openRemoteHosts: () -> Void
    /// A tinted window's field colour (the Terminal's theme), else the system's.
    @Environment(\.settingsInk) private var ink
    @State private var revealToken = false
    @State private var showQRCode = false
    @State private var copied = false
    @State private var note: String?

    private var status: WebShellStatusDTO? { store.webShell }
    private var enabled: Bool { status?.enabled ?? false }
    private var relayState: String { status?.relay_state ?? "off" }

    enum RelayKind: Equatable { case connected, connecting, failed, disconnected, off }

    static func relayKind(_ state: String) -> RelayKind {
        let lowered = state.lowercased()
        if lowered == "connected" { return .connected }
        if lowered == "off" || lowered.isEmpty { return .off }
        if lowered.hasPrefix("connecting") || lowered.hasPrefix("reconnecting") { return .connecting }
        if lowered.hasPrefix("failed") || lowered.hasPrefix("error") { return .failed }
        return .disconnected
    }

    private var statusColor: Color {
        guard enabled else { return .secondary.opacity(0.45) }
        switch Self.relayKind(relayState) {
        case .connected: return .green
        case .connecting, .disconnected: return .orange
        case .failed: return .red
        case .off: return status?.url != nil ? .green : .orange
        }
    }

    private var statusLabel: String {
        guard enabled else { return SL("Off") }
        switch Self.relayKind(relayState) {
        case .connected: return SL("Relay connected")
        case .connecting: return relayState.hasPrefix("reconnecting") ? SL("Reconnecting to relay…") : SL("Connecting to relay…")
        case .failed: return SL("Relay connection failed")
        case .disconnected: return SL("Relay disconnected")
        case .off:
            guard status?.url != nil else { return SL("Starting…") }
            return status?.via == "loopback" ? SL("Ready (this Mac only)") : SL("Ready (LAN)")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(SL("Web Shell")).font(.system(size: 13, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                SSStatusLine(color: statusColor, text: statusLabel, identifier: "fugue-web-shell-status")
            }
            .padding(.horizontal, 10)

            SSCard {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(SL("Permanent Web Shell URL"))
                        Text(SL("Open your Fugue workspace from any browser or phone with a persistent link. Works independently of Feishu."))
                            .ssDetail().fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    if store.busy.contains(.webshell) { ProgressView().controlSize(.small) }
                    Toggle(SL("Permanent Web Shell URL"), isOn: Binding(get: { enabled }, set: { value in
                        note = nil
                        if !value { showQRCode = false }
                        Task { await store.setWebShellEnabled(value) }
                    }))
                    .labelsHidden().toggleStyle(SSSwitchToggleStyle()).controlSize(.mini)
                    .disabled(store.busy.contains(.webshell))
                    .accessibilityIdentifier("fugue-web-shell-enabled")
                }
                .padding(10)
                if enabled {
                    SSCardRule()
                    urlSection
                    SSCardRule()
                    relaySection
                }
            }
            if let note { Text(note).font(.system(size: 11)).foregroundStyle(.secondary).padding(.horizontal, 10) }
            SSErrorText(text: store.errors[.webshell])
        }
    }

    private var maskedURL: String {
        guard let full = status?.url else { return SL("Unavailable") }
        if revealToken { return full }
        if let clean = status?.display_url { return clean + (clean.contains("?") ? "&" : "?") + "token=••••••••" }
        return full
    }

    private var sessionsText: String {
        let count = status?.active_sessions ?? 0
        if count == 0 { return SL("No active browser sessions") }
        if count == 1 { return SL("1 active browser session") }
        return SL(format: "%d active browser sessions", count)
    }

    private var urlSection: some View {
        let full = status?.url
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text(maskedURL).font(.system(size: 11, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("fugue-web-shell-url")
                Button { revealToken.toggle() } label: {
                    Image(systemName: revealToken ? "eye.slash" : "eye").font(.system(size: 11)).foregroundStyle(.secondary)
                        .frame(width: 22, height: 22).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(SL(revealToken ? "Hide access token" : "Show full URL"))
                .accessibilityIdentifier("fugue-web-shell-reveal-url")
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 6).fill(ink.field ?? Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.14), lineWidth: 1))

            HStack(spacing: 8) {
                Button {
                    guard let full else { return }
                    ssCopy(full)
                    copied = true
                    note = SL("Copied permanent Web Shell URL to clipboard.")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
                } label: {
                    Label(copied ? SL("Copied ✓") : SL("Copy URL"), systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.borderedProminent).controlSize(.small).disabled(full == nil)
                .accessibilityIdentifier("fugue-web-shell-copy-url")
                Button { showQRCode.toggle() } label: { Label(showQRCode ? SL("Hide QR") : SL("QR Code"), systemImage: "qrcode") }
                    .controlSize(.small).disabled(full == nil)
                    .accessibilityIdentifier("fugue-web-shell-toggle-qr")
                Button(SL("Open in Browser")) { if let full, let url = URL(string: full) { NSWorkspace.shared.open(url) } }
                    .controlSize(.small).disabled(full == nil)
                    .accessibilityIdentifier("fugue-web-shell-open-browser")
                Spacer(minLength: 4)
                Button(SL("Reset Link")) {
                    Task {
                        if await store.rotateWebShell() {
                            note = SL("Permanent URL rotated and previous browser sessions disconnected.")
                        }
                    }
                }
                .controlSize(.small)
                .accessibilityIdentifier("fugue-web-shell-rotate")
            }
            if showQRCode, let full {
                HStack(alignment: .center, spacing: 14) {
                    SSQRCodeView(text: full, side: 140, identifier: "fugue-web-shell-qr-image")
                    VStack(alignment: .leading, spacing: 6) {
                        Text(SL("Scan on your phone or tablet")).font(.system(size: 12.5, weight: .semibold))
                        Text(SL("Opens your live Fugue workspace and saves a 30-day session cookie. Add to Home Screen for a full-screen Web Shell."))
                            .ssDetail().fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .padding(10)
                .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 10))
            }
            Text(sessionsText).font(.system(size: 11)).foregroundStyle(.secondary)
                .accessibilityIdentifier("fugue-web-shell-active-sessions")
        }
        .padding(10)
    }

    private var relayText: String {
        switch Self.relayKind(relayState) {
        case .off: return SL("No relay: the link works on this Mac or its network only.")
        case .connected:
            if let url = status?.relay_public_url, !url.isEmpty { return SL(format: "Reachable through the relay at %@", url) }
            return SL("Relay connected")
        default:
            return statusLabel + (relayState.contains(":") ? " (\(relayState))" : "")
        }
    }

    private var relaySection: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(SL("Relay"))
                Text(relayText).ssDetail().lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("fugue-web-shell-relay-state")
            }
            Spacer(minLength: 8)
            Button(SL("Configure in Remote Hosts…"), action: openRemoteHosts).controlSize(.small)
                .accessibilityIdentifier("fugue-web-shell-open-remote-hosts")
        }
        .padding(10)
    }
}
