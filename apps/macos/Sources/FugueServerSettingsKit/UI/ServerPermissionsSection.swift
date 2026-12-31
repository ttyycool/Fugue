import AppKit
import SwiftUI

/// "System Permissions": the macOS permissions programs in the server's terminals get, as the
/// server reports them, with a button that has the server ask for each one (`permissions.v1`).
/// From a server without it (or one not reached), the panes to open by hand, as before.
struct ServerPermissionsSection: View {
    @ObservedObject var store: ServerSettingsStore
    /// How often the status is read again while shown (System Settings tells the server nothing).
    var refreshInterval: TimeInterval = 3

    private var report: ServerPermissionsDTO? { store.permissions }
    private var supported: Bool { store.supports(ServerSettingsFeature.permissions) }

    var body: some View {
        Section(header: SSSectionHeader("System Permissions"), footer: footer) {
            if supported, let report, !report.supported {
                Text(SL(format: "Not needed: a %@ server has no such permissions.", Self.platformName(report.platform)))
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("fugue-server-permissions-not-applicable")
            } else {
                if let app = report?.identity?.borrowedFrom {
                    Label(SL(format: "This server was started by an older version of %@, so its terminals still use %@'s permissions. Restart Fugue Server to give it its own.", app, app),
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("fugue-server-permissions-borrowed")
                }
                ForEach(ServerPermissionKind.allCases, id: \.self) { kind in
                    row(kind)
                }
            }
        }
        .task(id: supported) {
            guard supported else { return }
            await store.reloadPermissions()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(refreshInterval * 1_000_000_000))
                guard !Task.isCancelled else { return }
                await store.reloadPermissions()
            }
        }
    }

    private func row(_ kind: ServerPermissionKind) -> some View {
        let status = report?.status(kind)
        let needsRestart = report?.needsRestart(kind) == true
        return LabeledContent {
            HStack(spacing: 10) {
                if let status {
                    SSStatusLine(color: needsRestart ? .orange : Self.color(status),
                                 text: SL(needsRestart ? Self.restartLabel : status.label),
                                 identifier: "fugue-server-permission-\(kind.rawValue)-status")
                }
                if status != .granted {
                    button(kind)
                    if let app = revealableApp(kind) {
                        Button(SL("Show in Finder")) {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: app)])
                        }
                        .controlSize(.small)
                        .help(SL(Self.dragHint))
                        .accessibilityIdentifier("fugue-server-permission-\(kind.rawValue)-reveal")
                    }
                }
            }
        } label: {
            SSLabel(title: kind.title, subtitle: Self.detail(kind, report: report))
        }
    }

    /// What the permission is for and, until it is granted, the name to look for in its System
    /// Settings list (already in the settings language: the label leaves it as it is).
    static func detail(_ kind: ServerPermissionKind, report: ServerPermissionsDTO?) -> String {
        guard let report, report.status(kind) != .granted, let name = report.entry(kind)?.name else { return SL(kind.detail) }
        return SL(format: "%@ Listed as “%@” in System Settings.", SL(kind.detail), name)
    }

    static let restartLabel = "Granted, takes effect after restarting Fugue Server"
    static let dragHint = "Not in the list? Click “Show in Finder” and drag the app it shows into the list."
    static let staleEntryHint = "Switched on but still not granted? The entry is from an earlier build of the app: remove it with “−”, then add the app again."

    /// Which app to switch on. One name when every list has the same app (or the server names
    /// none: "Fugue Server", as it calls itself); otherwise each app with its lists, since macOS
    /// files Screen Recording and Full Disk Access under the app Fugue Server sits in.
    static func entriesHint(_ report: ServerPermissionsDTO?) -> String {
        let groups = report?.entryGroups ?? []
        guard groups.count > 1 else {
            let name = groups.first?.name ?? report?.identity?.bundle_name ?? "Fugue Server"
            return SL(format: "Programs in Fugue terminals get these permissions from Fugue Server, whichever app started it. Turn on “%@” in each list; macOS asks for it once.", name)
        }
        // "A, B" and "x; y" as the language writes lists.
        let chinese = ServerSettingsLocalization.language == .simplifiedChinese
        let apps = groups.map { group in
            SL(format: "“%@” under %@", group.name, group.kinds.map { SL($0.title) }.joined(separator: chinese ? "、" : ", "))
        }
        return SL(format: "Programs in Fugue terminals get these permissions from Fugue Server, whichever app started it. macOS lists them under different apps. Turn on %@.",
                  apps.joined(separator: chinese ? "；" : "; "))
    }

    /// The app on this Mac to drag into `kind`'s list when it is missing from it; nil for a
    /// remote server, one in no bundle, or a list that takes no app.
    private func revealableApp(_ kind: ServerPermissionKind) -> String? {
        guard supported, store.transport.isLocal, kind.acceptsDraggedApp else { return nil }
        return report?.appToAddByHand(kind)
    }

    /// A list was switched on by hand and the permission is still missing: the entry no longer
    /// matches the app (macOS keeps an entry for the signature it was made for).
    private var showsStaleEntryHint: Bool {
        ServerPermissionKind.allCases.contains { report?.status($0) == .denied }
    }

    private var showsRevealHint: Bool {
        ServerPermissionKind.allCases.contains { report?.status($0) != .granted && revealableApp($0) != nil }
    }

    @ViewBuilder
    private func button(_ kind: ServerPermissionKind) -> some View {
        if supported {
            Button(SL(kind.hasPrompt ? "Request…" : "Open System Settings")) {
                Task { await store.requestPermission(kind) }
            }
            .controlSize(.small)
            .disabled(store.requestingPermission != nil || !store.isConnected)
            .accessibilityIdentifier("fugue-server-permission-\(kind.rawValue)-request")
        } else if store.transport.isLocal {
            // An older server cannot ask: the pane, where the user adds the app it runs as.
            Button(SL("Open System Settings")) { NSWorkspace.shared.open(kind.settingsURL) }
                .controlSize(.small)
                .accessibilityIdentifier("fugue-server-permission-\(kind.rawValue)-open")
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 4) {
            if supported, report?.supported == false {
                // Linux, Windows: nothing to grant.
            } else if supported {
                Text(Self.entriesHint(report))
                    .accessibilityIdentifier("fugue-server-permissions-entries-hint")
                if showsRevealHint {
                    Text(SL(Self.dragHint))
                        .accessibilityIdentifier("fugue-server-permissions-drag-hint")
                }
                if showsStaleEntryHint {
                    Text(SL(Self.staleEntryHint))
                        .accessibilityIdentifier("fugue-server-permissions-stale-entry-hint")
                }
                if !store.transport.isLocal {
                    Text(SL("These are the permissions on the server's own machine: its prompts and System Settings open there."))
                }
            } else {
                Text(SL("This server does not report its permissions yet: update and restart Fugue Server. Until then, add the app that started the server to each list."))
            }
        }
        .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    static func color(_ status: ServerPermissionStatus) -> Color {
        switch status {
        case .granted: .green
        case .denied: .orange
        case .unknown, .notApplicable: .secondary
        }
    }

    static func platformName(_ platform: String) -> String {
        switch platform {
        case "linux": "Linux"
        case "windows": "Windows"
        case "macos": "macOS"
        default: platform
        }
    }
}

/// The section on its own, for a window of its own (the Terminal app's "Grant System
/// Permissions…").
public struct ServerPermissionsPanel: View {
    @ObservedObject var store: ServerSettingsStore

    public init(store: ServerSettingsStore) { self.store = store }

    public var body: some View {
        Form { ServerPermissionsSection(store: store) }
            .formStyle(.grouped)
            // The kit's own wording for the titles too: the Terminal's strings lack some of them
            // ("Accessibility" showed in English in its Chinese window).
            .environment(\.settingsLocalizer, .serverSettings)
    }
}
