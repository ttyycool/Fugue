import AppKit
import SwiftUI

/// Server: how it runs (status, version, where its log and settings are), its web port, LAN
/// access and its name, all from `server.info` / `server.get_config` and set with
/// `server.set_config`.
struct ServerPage: View {
    @ObservedObject var store: ServerSettingsStore
    /// Edits not applied yet; nil while the field shows the server's value.
    @State private var portDraft: String?
    @State private var nameDraft: String?
    @State private var revealToken = false
    @State private var copied = false

    private var config: ServerConfigReplyDTO.Config? { store.config?.config }
    private var inForce: ServerConfigReplyDTO.Config? { store.config?.inForce }

    var body: some View {
        Form {
            Section(header: SSSectionHeader("Fugue Server")) {
                LabeledContent(SL("Status")) {
                    SSStatusLine(color: .green, text: statusText, identifier: "fugue-server-status")
                }
                if let info = store.info {
                    LabeledContent(SL("Terminals")) {
                        Text(SL(format: "%d sessions · %d tabs · %d terminals", info.session_count ?? 0, info.window_count ?? 0, info.block_count ?? 0))
                            .foregroundStyle(.secondary)
                    }
                }
                if let log = logPath {
                    LabeledContent(SL("Log")) { pathRow(log, identifier: "fugue-server-log-path") }
                }
                if let path = store.config?.path {
                    LabeledContent(SL("Settings file")) { pathRow(path, identifier: "fugue-server-config-path") }
                }
            }

            ServerPermissionsSection(store: store)

            Section(header: SSSectionHeader("Network")) {
                LabeledContent(SL("Web port")) {
                    HStack(spacing: 6) {
                        TextField("", text: Binding(get: { portDraft ?? config.map { String($0.http_port) } ?? "" },
                                                    set: { portDraft = $0 }))
                            .labelsHidden().textFieldStyle(.roundedBorder).multilineTextAlignment(.leading).frame(width: 90)
                            .font(.system(size: 12, design: .monospaced))
                            .disabled(isOverridden("http_port"))
                            .onSubmit(applyPort)
                            .accessibilityIdentifier("fugue-server-port")
                        if portDraft != nil {
                            Button(SL("Apply"), action: applyPort).buttonStyle(.borderedProminent).controlSize(.small)
                                .accessibilityIdentifier("fugue-server-port-apply")
                        }
                    }
                }
                if let listening = store.config?.http?.listening {
                    LabeledContent(SL("Listening on")) { Text(listening).font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary).textSelection(.enabled) }
                }
                if let error = store.config?.http?.error, !error.isEmpty {
                    Label(error, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.red)
                }
                Toggle(isOn: Binding(get: { inForce?.allow_lan ?? false },
                                     set: { value in Task { await store.setServerConfig(["allow_lan": value]) } })) {
                    SSLabel(title: "Allow LAN access",
                            subtitle: "Fugue Server listens on every network interface, so phones and other machines on this network can connect. Its token still guards it.")
                }
                .disabled(isOverridden("allow_lan") || store.busy.contains(.server))
                .accessibilityIdentifier("fugue-server-allow-lan")
                LabeledContent(SL("Name")) {
                    TextField("", text: Binding(get: { nameDraft ?? config?.node_name ?? "" }, set: { nameDraft = $0 }),
                              prompt: Text(verbatim: Host.current().localizedName ?? ""))
                        .labelsHidden().textFieldStyle(.roundedBorder).multilineTextAlignment(.leading).frame(width: 220)
                        .disabled(isOverridden("node_name"))
                        .onSubmit(applyName)
                        .accessibilityIdentifier("fugue-server-node-name")
                }
                Text(SL("How other machines and the relay list this server.")).font(.caption).foregroundStyle(.secondary)
                if nameDraft != nil {
                    HStack {
                        Spacer()
                        Button(SL("Revert")) { nameDraft = nil }.controlSize(.small)
                        Button(SL("Apply"), action: applyName).buttonStyle(.borderedProminent).controlSize(.small)
                            .accessibilityIdentifier("fugue-server-node-name-apply")
                    }
                }
                if let token = inForce?.auth_token, !token.isEmpty {
                    LabeledContent(SL("Access token")) {
                        HStack(spacing: 4) {
                            Text(revealToken ? token : String(repeating: "•", count: 12))
                                .font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                            Button { revealToken.toggle() } label: { Image(systemName: revealToken ? "eye.slash" : "eye") }
                                .buttonStyle(.borderless)
                            Button(copied ? SL("Copied") : SL("Copy Token")) {
                                ssCopy(token)
                                copied = true
                                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false }
                            }
                            .controlSize(.small)
                        }
                    }
                }
                if let note = overriddenNote {
                    Label(note, systemImage: "lock").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if let error = store.errors[.server] {
                    Label(error, systemImage: "exclamationmark.circle.fill").font(.caption).foregroundStyle(.red).textSelection(.enabled)
                }
            }
        }
        .formStyle(.grouped)
        .padding(.top, -8)
    }

    private var statusText: String {
        guard let info = store.info else { return SL("Running") }
        var parts = [SL("Running")]
        if let version = info.version, !version.isEmpty { parts.append("v" + version) }
        if let uptime = info.uptime_seconds { parts.append(SL(format: "up %@", Self.duration(uptime))) }
        if let pid = info.server_pid { parts.append("pid \(pid)") }
        return parts.joined(separator: " · ")
    }

    static func duration(_ seconds: Int) -> String {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = seconds >= 86_400 ? [.day, .hour] : seconds >= 3600 ? [.hour, .minute] : [.minute, .second]
        formatter.unitsStyle = .abbreviated
        var calendar = Calendar.current
        calendar.locale = ServerSettingsLocalization.language.locale
        formatter.calendar = calendar
        return formatter.string(from: TimeInterval(seconds)) ?? "\(seconds)s"
    }

    /// The log an app started the server with (`server.log` in its runtime directory).
    private var logPath: String? {
        guard let dir = store.info?.runtime_dir, !dir.isEmpty else { return nil }
        return (dir as NSString).appendingPathComponent("server.log")
    }

    private func pathRow(_ path: String, identifier: String) -> some View {
        HStack(spacing: 6) {
            Text(path).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                .accessibilityIdentifier(identifier)
            if store.transport.isLocal, FileManager.default.fileExists(atPath: path) {
                Button { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) } label: {
                    Image(systemName: "magnifyingglass.circle")
                }
                .buttonStyle(.borderless)
                .help(SL("Show in Finder"))
            }
        }
    }

    private func isOverridden(_ field: String) -> Bool { store.config?.isOverridden(field) ?? false }

    private var overriddenNote: String? {
        let names = ["http_port": SL("web port"), "allow_lan": SL("LAN access"), "node_name": SL("name")]
        let fields = names.keys.sorted().filter(isOverridden).compactMap { names[$0] }
        guard !fields.isEmpty else { return nil }
        return SL(format: "Fugue Server was started with the %@ on its command line or in its environment. It cannot be changed here while that run lasts.", fields.joined(separator: ", "))
    }

    private func applyPort() {
        guard let draft = portDraft?.trimmingCharacters(in: .whitespaces) else { return }
        guard let port = Int(draft), (1...65535).contains(port) else {
            store.errors[.server] = SL(format: "“%@” has an invalid port. Ports are 1 to 65535.", draft)
            return
        }
        Task {
            if await store.setServerConfig(["http_port": port]) { portDraft = nil }
        }
    }

    private func applyName() {
        guard let draft = nameDraft else { return }
        Task {
            if await store.setServerConfig(["node_name": draft.trimmingCharacters(in: .whitespacesAndNewlines)]) { nameDraft = nil }
        }
    }
}
