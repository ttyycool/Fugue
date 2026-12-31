import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Remote Hosts: the hosts this server keeps for every client (`remote_hosts.*`), the relay it
/// registers with (`server.set_config`), the other servers on that relay, and how another
/// machine connects to this one. Laid out as the Terminal app's Remote Hosts page.
struct RemoteHostsPage: View {
    @ObservedObject var store: ServerSettingsStore
    @Environment(\.serverSettingsHosting) private var hosting
    @State private var editing: HostEditorModel?
    @State private var removing: RemoteHostDTO?

    /// Opens the Add / Edit dialog: as this page's sheet, or in the host app's own window.
    private func present(_ model: HostEditorModel) {
        if let present = hosting.presentHostEditor {
            present(ServerSettingsHostEditor(model: model, store: store, hosting: hosting))
        } else {
            editing = model
        }
    }

    private func remove(_ host: RemoteHostDTO) {
        if hosting.confirmsHostRemoval {
            removing = host
        } else {
            removeNow(host)
        }
    }

    /// Through the host app when it removes hosts itself, else `remote_hosts.remove`.
    private func removeNow(_ host: RemoteHostDTO) {
        let (store, removeHost) = (store, hosting.removeHost)
        Task {
            if let removeHost {
                await removeHost(host)
                await store.reload(.remoteHosts)
            } else {
                await store.removeRemoteHost(id: host.id)
            }
        }
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(SL("Remote Hosts")).font(.headline)
                        Text(SL("Add a Fugue HTTP, HTTPS, Relay, or SSH address to use its sessions in every window."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 12)
                    Button(SL("Add Remote Host…")) { present(HostEditorModel()) }
                        .buttonStyle(.borderedProminent)
                        .disabled(!store.supports(ServerSettingsFeature.remoteHosts))
                        .accessibilityIdentifier("fugue-remote-hosts-add")
                }
                .padding(.vertical, 2)
            }
            .id("remote-hosts")

            Section(header: SSSectionHeader("Configured Hosts")) {
                if !store.supports(ServerSettingsFeature.remoteHosts) {
                    Text(SL("This Fugue Server does not keep a remote host list. Update it to share hosts between Fugue and Fugue Agents."))
                        .font(.caption).foregroundStyle(.secondary)
                } else if store.remoteHosts.isEmpty {
                    Text(SL("No remote hosts added yet. Click \"Add Remote Host…\" to connect to a Linux, macOS, or Windows Fugue Server over SSH, Relay, or HTTP."))
                        .font(.caption).foregroundStyle(.secondary).padding(.vertical, 6)
                } else {
                    ForEach(store.remoteHosts) { host in
                        RemoteHostRow(host: host, edit: { present(HostEditorModel(host: host)) }, remove: { remove(host) })
                    }
                }
                if let error = store.errors[.remoteHosts] {
                    Label(error, systemImage: "exclamationmark.circle.fill").font(.caption).foregroundStyle(.red).textSelection(.enabled)
                }
            }

            if store.transport.isLocal {
                DiscoveredServersSection(store: store, present: present)
                    .id("remote-hosts-mesh")
            }
            RelaySection(store: store)
                .id("remote-hosts-relay")
            RelayMachinesSection(store: store, connect: { node, base in
                present(HostEditorModel(name: node.name, address: node.relayConnectURL(relayBaseURL: base),
                                        choices: HostEditorModel.choices(for: node, relayBaseURL: base),
                                        authRequired: node.authRequired))
            })
            .id("remote-hosts-discovery")
            PairingSection(store: store)
                .id("remote-hosts-this-mac")
        }
        .formStyle(.grouped)
        .padding(.top, -8)
        .sheet(item: $editing) { model in
            HostEditorSheet(model: model, store: store) { editing = nil }
                .settingsInputsWithoutFocusRing()
        }
        .confirmationDialog(SL(format: "Remove %@?", removing?.name ?? ""), isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button(SL("Remove"), role: .destructive) {
                if let host = removing { removeNow(host) }
                removing = nil
            }
            Button(SL("Cancel"), role: .cancel) { removing = nil }
        } message: {
            Text(SL("Fugue and Fugue Agents stop showing its sessions. The sessions keep running on that host."))
        }
    }
}

/// A configured host, as the Terminal's `RemoteHostSettingsRow`: the name with its kind, the
/// address, then Edit and Remove as icons. The Terminal's row also shows its own connection to
/// the host (a status dot and line, New Session, Disconnect or Reconnect); these settings hold
/// no connection of their own, so that part is the host app's (`ServerSettingsHosting.hostRow`).
private struct RemoteHostRow: View {
    let host: RemoteHostDTO
    let edit: () -> Void
    let remove: () -> Void
    @Environment(\.serverSettingsHosting) private var hosting

    var body: some View {
        HStack(spacing: 10) {
            if let leading = hosting.hostRow.leading { leading(host) }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(host.name)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                    Text(badge)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Color.secondary.opacity(0.14), in: Capsule())
                        .foregroundStyle(.secondary)
                    if host.allow_peer_control, hosting.showsHostPeerControl { SSBadge(text: SL("Can control this Mac"), color: .orange) }
                }
                Text(host.address)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                if let status = hosting.hostRow.status { status(host) }
            }
            Spacer(minLength: 8)
            if let actions = hosting.hostRow.actions { actions(host) }
            Button(action: edit) { Image(systemName: "pencil") }
                .buttonStyle(.borderless)
                .help(SL("Edit Host…"))
                .accessibilityLabel(SL("Edit Host…"))
                .accessibilityIdentifier("fugue-remote-host-edit-" + host.id)
            Button(role: .destructive, action: remove) { Image(systemName: "trash") }
                .buttonStyle(.borderless)
                .help(SL("Remove Host"))
                .accessibilityIdentifier("fugue-remote-host-remove-" + host.id)
        }
        .padding(.vertical, 3)
        .contextMenu {
            Button(action: edit) { Label(SL("Edit Host…"), systemImage: "pencil") }
            Divider()
            if let items = hosting.hostRow.menuItems {
                items(host)
                Divider()
            }
            Button(role: .destructive, action: remove) { Label(SL("Remove Host"), systemImage: "trash") }
        }
        // A group with its own identifier: without `.contain` the row's identifier replaced its
        // buttons' (Edit was not `fugue-remote-host-edit-…`, the Terminal's name for it).
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("fugue-remote-host-" + host.id)
    }

    private var badge: String {
        if host.isRelayed { return SL("Relay") }
        return HostEditorModel.kindLabel(host.kind)
    }
}

struct SSBadge: View {
    let text: String
    let color: Color
    var body: some View {
        Text(text).font(.caption2.weight(.medium))
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(color.opacity(0.14), in: Capsule())
            .foregroundStyle(color)
    }
}

// MARK: - Adding and editing a host

final class HostEditorModel: ObservableObject, Identifiable {
    /// A route to a discovered machine: through the relay, or one of its direct URLs.
    struct Choice: Equatable, Hashable {
        var title: String
        var address: String
    }

    let id = UUID()
    let hostID: String?
    @Published var name: String
    @Published var address: String
    @Published var token = ""
    @Published var allowPeerControl: Bool
    @Published var note: String?
    @Published var error: String?
    let hadToken: Bool
    let choices: [Choice]
    /// A discovered machine's own `authRequired`; nil for an address typed in.
    let authRequired: Bool?

    init(host: RemoteHostDTO? = nil, name: String = "", address: String = "", choices: [Choice] = [], authRequired: Bool? = nil) {
        hostID = host?.id
        self.name = host?.name ?? name
        self.address = host?.address ?? address
        allowPeerControl = host?.allow_peer_control ?? false
        hadToken = host?.has_token ?? false
        token = host?.token ?? ""
        self.choices = choices
        self.authRequired = authRequired
    }

    /// A host the app holds itself, to edit.
    init(editing id: String, name: String, address: String, token: String?) {
        hostID = id
        self.name = name
        self.address = address
        allowPeerControl = false
        hadToken = !(token ?? "").isEmpty
        self.token = token ?? ""
        choices = []
        authRequired = nil
    }

    /// "Via Relay", then "Direct (host:port)" for each direct URL (`RelayNodeDirectory.addressChoices`).
    static func choices(for node: RelayNodeDTO, relayBaseURL: String) -> [Choice] {
        var out = [Choice(title: SL("Via Relay"), address: node.relayConnectURL(relayBaseURL: relayBaseURL))]
        for url in node.directUrls {
            let shown = URLComponents(string: url).map { ($0.host ?? url) + ($0.port.map { ":\($0)" } ?? "") } ?? url
            out.append(Choice(title: SL(format: "Direct (%@)", shown), address: url))
        }
        return out
    }

    /// The Terminal's symbols (`RemoteHostAddressKind.symbol`).
    static func kindSymbol(_ kind: String) -> String {
        switch kind {
        case "ssh": return "lock.shield"
        case "https": return "lock.fill"
        case "unixSocket": return "point.3.connected.trianglepath.dotted"
        default: return "network"
        }
    }

    static func kindLabel(_ kind: String) -> String {
        switch kind {
        case "ssh": return "SSH"
        case "https": return "HTTPS"
        case "unixSocket": return SL("Socket")
        default: return "HTTP"
        }
    }

    /// What is typed, read as the Terminal's dialog reads it (`http(s)://`, `ws(s)://`,
    /// `ssh://` or `user@host`, a bare `host:port`, a socket path); nil while it names no host.
    var parsed: RemoteHostAddress? { try? RemoteHostAddress.parse(address).get() }

    /// `http`, `https`, `ssh` or `unixSocket` for what is typed; nil while it names none.
    var kind: String? { parsed?.kind }

    /// Why the address cannot be saved, in the Terminal's words; nil when it names a host.
    var addressError: String? {
        if case .failure(let error) = RemoteHostAddress.parse(address) { return error.localizedDescription }
        return nil
    }

    var isRelayed: Bool { parsed?.isRelayed ?? false }
    var isEditing: Bool { hostID != nil }
    var needsTokenField: Bool { kind == "http" || kind == "https" || (kind == nil && !token.isEmpty) }

    /// New HTTP(S) and relay hosts need the server's token before Connect is offered. A
    /// discovered machine's own `authRequired` counts only while the address is still one of its.
    var tokenRequired: Bool {
        guard !isEditing, let parsed, parsed.isWeb else { return false }
        let discovered = choices.contains { (try? RemoteHostAddress.parse($0.address).get())?.normalized == parsed.normalized }
        return discovered ? (authRequired ?? true) : true
    }

    /// Connect stays off while a required token is neither typed in nor part of a link typed
    /// into the address.
    var tokenMissing: Bool {
        tokenRequired && token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && (parsed?.token ?? "").isEmpty
    }

    /// The route the address is one of (a discovered machine's relay path or a direct URL), as
    /// the route picker shows it; picking one puts its address in the field.
    var selectedChoice: String {
        get {
            let current = parsed?.normalized
            return choices.first { (try? RemoteHostAddress.parse($0.address).get())?.normalized == current }?.address ?? ""
        }
        set {
            guard !newValue.isEmpty else { return }
            address = newValue
            note = nil
        }
    }

    var submitDisabled: Bool {
        address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || (isEditing && name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) || tokenMissing
    }

    /// A pasted pairing link (more than one character arrived at once): its token moves to the
    /// token field, out of sight, and the address becomes the one that is saved. A link typed by
    /// hand stays as typed and fills the token field while that is empty. The Terminal's rule.
    func addressChanged(from old: String = "") {
        error = nil
        guard let parsed, let found = parsed.token, !found.isEmpty else { return }
        if address.count - old.count > 1, address != parsed.normalized {
            token = found
            address = parsed.normalized
        } else if token.isEmpty {
            token = found
        }
    }

    /// Reads a pairing QR code's link into the address and token: the first of the code's texts
    /// that is a host address, as the address field would read it. The code wins over an address
    /// already in the dialog that names another host or tunnel, and the note says so. True when
    /// the code gave an address without a token: the token is still to type.
    @discardableResult
    func importQR(_ texts: [String]?) -> Bool {
        guard let texts else {
            error = SL("The clipboard holds no image. Copy a screenshot of the QR code first.")
            return false
        }
        guard !texts.isEmpty else {
            error = SL("No QR code found in that image.")
            note = nil
            return false
        }
        guard let read = texts.lazy.compactMap({ try? RemoteHostAddress.parse($0).get() }).first else {
            let shown = texts[0].count > 80 ? String(texts[0].prefix(80)) + "…" : texts[0]
            error = SL(format: "The QR code does not hold a Fugue address: %@", shown)
            note = nil
            return false
        }
        var replaced: String?
        if let current = parsed, current.normalized.lowercased() != read.normalized.lowercased() { replaced = current.normalized }
        error = nil
        address = read.normalized
        var notes: [String] = []
        if let replaced {
            notes.append(SL(format: "The QR code points to %@, not %@: using the QR code's address.", read.normalized, replaced))
        } else {
            notes.append(SL("Address read from the QR code."))
        }
        let found = read.token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if found.isEmpty {
            notes.append(SL("It holds no token: enter the server's token."))
        } else {
            token = found
            notes.append(SL("Token filled in from the QR code."))
        }
        note = notes.joined(separator: " ")
        return found.isEmpty
    }
}

/// Add Remote Host / Edit Remote Host, laid out as the Terminal's dialog (`RemoteHostSheet`): the
/// headline with its icon, the address with its kind, the token for HTTP(S) hosts, the name, then
/// Import QR Code…, Cancel and Connect / Save. "Allow this host to control this Mac's terminals"
/// is a setting the server keeps per host that the Terminal's dialog has no row for.
struct HostEditorSheet: View {
    @ObservedObject var model: HostEditorModel
    @ObservedObject var store: ServerSettingsStore
    let done: () -> Void
    @State private var saving = false
    @State private var showToken = false
    @State private var dropTargeted = false
    @FocusState private var focused: Field?
    @Environment(\.serverSettingsHosting) private var hosting

    private enum Field: Hashable { case address, token, name }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Group {
                    if !model.isEditing, let icon = hosting.addHostIcon {
                        icon()
                    } else {
                        Image(systemName: model.isEditing ? "pencil.circle.fill" : "globe")
                            .font(.system(size: 20, weight: .medium))
                    }
                }
                .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(SL(model.isEditing ? "Edit Remote Host" : "Add Remote Host"))
                        .font(.headline)
                    Text(SL(model.isEditing ? "Changes are saved locally on this Mac." : "Fugue connects to the address and saves it on this Mac."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                if model.isEditing {
                    nameRow("Host Name")
                    addressRow
                    if model.needsTokenField { tokenRow }
                } else {
                    if model.choices.count > 1 { routeRow }
                    addressRow
                    if model.needsTokenField { tokenRow }
                    nameRow("Name (Optional)")
                }
                if hosting.showsHostPeerControl {
                    Toggle(isOn: $model.allowPeerControl) {
                        SSLabel(title: "Allow this host to control this Mac's terminals",
                                subtitle: "`fugue --host` on that machine can list, read and type into this Mac's terminals through Fugue Agents.")
                    }
                    .toggleStyle(SSSwitchToggleStyle())
                    .controlSize(.mini)
                    .accessibilityIdentifier("fugue-remote-host-peer-control")
                }
                if let note = model.note {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "qrcode")
                            .foregroundStyle(Color.accentColor)
                            .font(.caption)
                        Text(note)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityIdentifier("fugue-remote-host-qr-note")
                }
            }

            if saving {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(SL(model.kind == "ssh" ? "Reaching the host over SSH…" : "Connecting to Fugue Server…"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if let error = model.error ?? store.errors[.remoteHosts] {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .font(.caption)
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
            }

            HStack {
                Menu {
                    Button(SL("From Image File…")) { importFromFile() }
                    Button(SL("From Clipboard")) { importQR(ServerSettingsQRCode.decode(pasteboard: .general)) }
                } label: {
                    Label(SL("Import QR Code…"), systemImage: "qrcode.viewfinder")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(saving)
                .help(SL("Read the address and token from a pairing QR code: an image file, an image on the clipboard, or an image dropped onto this dialog."))
                .accessibilityIdentifier("fugue-remote-host-import-qr")
                Spacer()
                Button(SL("Cancel"), action: done)
                    .keyboardShortcut(.cancelAction)
                Button(SL(model.isEditing ? "Save" : "Connect")) { save() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(model.submitDisabled || saving)
                    .accessibilityIdentifier("fugue-host-editor-save")
            }
        }
        .padding(20)
        .frame(width: 440)
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    .padding(4)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL, .image], isTargeted: $dropTargeted) { providers in importQR(from: providers) }
        .environment(\.settingsLocalizer, .serverSettings)
        .environment(\.locale, ServerSettingsLocalization.language.locale)
        .onAppear {
            store.errors[.remoteHosts] = nil
            // The name of a host being edited or already addressed (a discovered machine), else
            // the address, as the Terminal's dialog starts.
            focused = model.isEditing || !model.address.isEmpty ? .name : .address
        }
    }

    private var addressRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(SL("Host Address"))
                    .font(.subheadline.weight(.medium))
                Spacer()
                if let kind = model.kind {
                    Label(model.isRelayed ? SL("Relay") : HostEditorModel.kindLabel(kind),
                          systemImage: model.isRelayed ? "arrow.triangle.branch" : HostEditorModel.kindSymbol(kind))
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                }
            }
            TextField("ssh://me@host, https://host, /sock", text: $model.address)
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))
                .focused($focused, equals: .address)
                .disabled(saving)
                .onChange(of: model.address) { old, _ in model.addressChanged(from: old) }
                .onSubmit(save)
                .accessibilityIdentifier("fugue-host-editor-address")
        }
    }

    private var routeRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(SL("Connect Through"))
                .font(.subheadline.weight(.medium))
            Picker(SL("Connect Through"), selection: $model.selectedChoice) {
                ForEach(model.choices, id: \.address) { Text($0.title).tag($0.address) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .disabled(saving)
            .accessibilityIdentifier("fugue-remote-host-route")
        }
    }

    private var tokenPlaceholder: String {
        // Where the host app saves, an emptied field removes the token: nothing is "kept".
        if model.isEditing, model.hadToken, model.token.isEmpty, hosting.saveHost == nil { return SL("Saved; type to replace") }
        return model.tokenRequired ? SL("The server's token, from its pairing link or QR code")
            : SL("Optional Bearer token (auto-filled from ?token= URL)")
    }

    private var tokenRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(SL("Access Token"))
                    .font(.subheadline.weight(.medium))
                if model.tokenRequired {
                    Text(SL("Required"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(model.tokenMissing ? Color.orange : Color.secondary)
                }
            }
            HStack(spacing: 6) {
                Group {
                    if showToken {
                        TextField(tokenPlaceholder, text: $model.token)
                    } else {
                        SecureField(tokenPlaceholder, text: $model.token)
                    }
                }
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))
                .focused($focused, equals: .token)
                .disabled(saving)
                .onChange(of: model.token) { _, _ in model.error = nil }
                .onSubmit(save)
                .accessibilityIdentifier("fugue-remote-host-token")
                Button { showToken.toggle() } label: { Image(systemName: showToken ? "eye.slash" : "eye") }
                    .buttonStyle(.borderless)
                    .help(SL(showToken ? "Hide Token" : "Show Token"))
            }
            if model.tokenMissing {
                Text(SL("Enter the server's token, or import the QR code from its Remote Hosts page (fugue pairing on a server without the app). Discovery never fills it in."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("fugue-remote-host-token-required")
            }
        }
    }

    private func nameRow(_ title: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(SL(title))
                .font(.subheadline.weight(.medium))
            TextField(model.parsed?.displayHost ?? SL("Display name in sidebar"), text: $model.name)
                .textFieldStyle(.roundedBorder)
                .focused($focused, equals: .name)
                .disabled(saving)
                .onChange(of: model.name) { _, _ in model.error = nil }
                .onSubmit(save)
                .accessibilityIdentifier("fugue-host-editor-name")
        }
    }

    private func importFromFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = SL("Choose an image of the host's pairing QR code")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        importQR(NSImage(contentsOf: url).map(ServerSettingsQRCode.decode) ?? [])
    }

    /// Fills the dialog from a QR code's texts; a code without a token leaves the token to type.
    private func importQR(_ texts: [String]?) {
        if model.importQR(texts) { focused = .token }
    }

    /// An image, or an image file, dropped onto the dialog.
    private func importQR(from providers: [NSItemProvider]) -> Bool {
        guard !saving, let provider = providers.first else { return false }
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                let texts = url.flatMap { NSImage(contentsOf: $0) }.map { ServerSettingsQRCode.decode($0) } ?? []
                DispatchQueue.main.async { importQR(texts) }
            }
            return true
        }
        if provider.canLoadObject(ofClass: NSImage.self) {
            _ = provider.loadObject(ofClass: NSImage.self) { image, _ in
                let texts = (image as? NSImage).map { ServerSettingsQRCode.decode($0) } ?? []
                DispatchQueue.main.async { importQR(texts) }
            }
            return true
        }
        return false
    }

    private func save() {
        guard !model.submitDisabled, !saving else { return }
        // Refused here with the Terminal's words; the server would refuse it with its own.
        if let invalid = model.addressError {
            model.error = invalid
            return
        }
        saving = true
        let name = model.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let address = model.address.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = model.token.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            let ok: Bool
            if let saveHost = hosting.saveHost {
                // The host app saves (and connects): what was typed, as typed.
                let failure = await saveHost(.init(hostID: model.hostID, name: model.name, address: model.address, token: model.token))
                model.error = failure
                ok = failure == nil
                if ok { await store.reload(.remoteHosts) }
            } else if let id = model.hostID {
                ok = await store.updateRemoteHost(id: id, name: name, address: address,
                                                  token: token.isEmpty && model.hadToken ? nil : token,
                                                  allowPeerControl: model.allowPeerControl)
            } else {
                ok = await store.addRemoteHost(name: name, address: address, token: token, allowPeerControl: model.allowPeerControl)
            }
            saving = false
            if ok { done() }
        }
    }
}

// MARK: - The relay

/// The relay drafts: the server's values until the user edits one.
private struct RelaySection: View {
    @ObservedObject var store: ServerSettingsStore
    @State private var enabledDraft: Bool?
    @State private var urlDraft: String?
    @State private var tokenDraft: String?
    @State private var nodeNameDraft: String?
    @State private var validation: String?
    @State private var copiedDeploy = false

    private var config: ServerConfigReplyDTO.Config? { store.config?.config }
    private var enabled: Bool { enabledDraft ?? config?.relay_enabled ?? false }
    private var url: String { urlDraft ?? config?.relay_url ?? "" }
    private var token: String { tokenDraft ?? config?.relay_auth_token ?? "" }
    private var nodeName: String { nodeNameDraft ?? config?.node_name ?? "" }
    private var dirty: Bool { enabledDraft != nil || urlDraft != nil || tokenDraft != nil || nodeNameDraft != nil }
    private var hostNamePrompt: String {
        let name = store.config?.inForce.node_name ?? ""
        return name.isEmpty ? SL("This Mac's host name") : name
    }
    private var overriddenNote: String? {
        var fields: [String] = []
        if overridden("relay_url") { fields.append(SL("relay address")) }
        if overridden("relay_auth_token") { fields.append(SL("relay access token")) }
        if overridden("node_name") { fields.append(SL("name")) }
        guard !fields.isEmpty else { return nil }
        return SL(format: "Fugue Server was started with the %@ on its command line or in its environment (--relay, --relay-auth-token, --node-name). It cannot be changed here while that run lasts.", fields.joined(separator: ", "))
    }
    private func overridden(_ field: String) -> Bool { store.config?.isOverridden(field) ?? false }

    var body: some View {
        Section(header: SSSectionHeader("Relay Server")) {
            Toggle(isOn: Binding(get: { enabled }, set: { enabledDraft = $0 })) {
                SSLabel(title: "Connect to a relay",
                        subtitle: "This Mac's Fugue Server registers with one relay. Other machines on it can then find and reach this Mac from anywhere, with its token.")
            }
            .disabled(overridden("relay_url"))
            .accessibilityIdentifier("fugue-relay-enabled")
            LabeledContent(SL("Relay address")) {
                TextField("", text: Binding(get: { url }, set: { urlDraft = $0 }), prompt: Text(verbatim: "relay.example.com:8765"))
                    .labelsHidden().textFieldStyle(.roundedBorder).font(.system(size: 12, design: .monospaced)).frame(width: 260)
                    .disabled(overridden("relay_url"))
                    .onSubmit(apply)
                    .accessibilityIdentifier("fugue-relay-url")
            }
            LabeledContent(SL("Relay access token")) {
                SSRevealableSecureField(text: Binding(get: { token }, set: { tokenDraft = $0 }),
                                        prompt: SL("Printed by the relay's deploy script"), identifier: "fugue-relay-token")
                    .disabled(overridden("relay_auth_token"))
                    .onSubmit(apply)
            }
            LabeledContent(SL("This Mac's name on the relay")) {
                TextField("", text: Binding(get: { nodeName }, set: { nodeNameDraft = $0 }), prompt: Text(verbatim: hostNamePrompt))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 260)
                    .disabled(overridden("node_name"))
                    .onSubmit(apply)
                    .accessibilityIdentifier("fugue-relay-node-name")
            }
            if let note = overriddenNote {
                Label(note, systemImage: "lock")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("fugue-relay-overridden")
            }
            if enabled, (try? RelayAddress.parse(url).get())?.isCleartext == true {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10.5)).foregroundStyle(.orange)
                    Text(SL("This address is not encrypted (http). Anyone on the network path can read access links, session tokens and everything typed in the web terminal. Use an https:// address to encrypt the connection."))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            if let error = validation ?? store.errors[.relay] {
                Label(error, systemImage: "exclamationmark.circle.fill").font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    .accessibilityIdentifier("fugue-relay-validation-error")
            }
            HStack(spacing: 8) {
                Circle().fill(status.color).frame(width: 7, height: 7)
                Text(status.text).font(.caption).foregroundStyle(status.bad ? Color.red : Color.secondary)
                    .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                    .accessibilityIdentifier("fugue-relay-status")
                Spacer(minLength: 8)
                if store.busy.contains(.relay) { ProgressView().controlSize(.small) }
                if dirty {
                    Button(SL("Revert")) { revert() }.controlSize(.small)
                }
                Button(SL("Apply"), action: apply)
                    .buttonStyle(.borderedProminent).controlSize(.small)
                    .disabled(!dirty || store.busy.contains(.relay))
                    .accessibilityIdentifier("fugue-relay-apply")
            }
            DisclosureGroup(SL("Deploy a relay server")) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(SL("On a server both machines can reach (Python 3.7+, port open):")).font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        Text(deployCommand).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.secondary)
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button {
                            ssCopy(deployCommand)
                            copiedDeploy = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copiedDeploy = false }
                        } label: {
                            Image(systemName: copiedDeploy ? "checkmark" : "doc.on.doc").foregroundStyle(copiedDeploy ? Color.green : Color.secondary)
                        }
                        .buttonStyle(.borderless)
                        .help(SL("Copy deploy command"))
                    }
                    Text(SL("The script prints the relay's access token: paste it into Relay access token above. Every machine that uses this relay needs the same relay token, and its own server token to be connected to."))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, 4)
            }
            .font(.callout)
        }
    }

    /// For the port of the address being typed, else the default.
    private var deployCommand: String {
        RelayAddress.deployCommand(
            port: (try? RelayAddress.parse(url).get()).flatMap { URLComponents(string: $0.baseURL)?.port } ?? RelayAddress.defaultPort)
    }

    private var status: RelayStatusLine { RelayStatusLine.make(store.config, readError: store.errors[.relay] ?? store.errors[.server]) }

    private func revert() {
        enabledDraft = nil
        urlDraft = nil
        tokenDraft = nil
        nodeNameDraft = nil
        validation = nil
    }

    private func apply() {
        validation = nil
        let patch: [String: Any]
        switch RelayPatch.make(enabled: enabled, url: url, token: token, nodeName: nodeNameDraft, overridden: overridden) {
        case .success(let made): patch = made
        case .failure(let invalid): validation = invalid.message; return
        }
        Task {
            if await store.setServerConfig(patch, area: .relay) {
                revert()
                store.refreshRelayNodes()
            }
        }
    }
}

/// The `server.set_config` patch for the relay section's drafts: the address as the server reads
/// it (cleared when the relay is off and the field empty), the token trimmed, the name only when
/// it was edited. A field the command line set for this run is left out.
enum RelayPatch {
    struct Invalid: Error, Equatable { var message: String }

    static func make(enabled: Bool, url: String, token: String, nodeName: String?, overridden: (String) -> Bool) -> Result<[String: Any], Invalid> {
        var patch: [String: Any] = [:]
        if !overridden("relay_url") {
            let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty || enabled {
                switch RelayAddress.parse(trimmed) {
                case .success(let address): patch["relay_url"] = address.raw
                case .failure(let error): return .failure(Invalid(message: error.localizedDescription))
                }
            } else {
                patch["relay_url"] = ""
            }
            patch["relay_enabled"] = enabled
        }
        if !overridden("relay_auth_token") {
            let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
            guard RelayAddress.isValidToken(trimmed) else {
                return .failure(Invalid(message: SL("The relay access token cannot contain spaces or non-ASCII characters.")))
            }
            patch["relay_auth_token"] = trimmed
        }
        if !overridden("node_name"), let nodeName {
            patch["node_name"] = nodeName.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return .success(patch)
    }
}

/// No second host list or token store. An existing route opens the original
/// saved host. A new destination starts with an empty secure token field.
private struct DiscoveredServersSection: View {
    struct Node: Decodable, Identifiable {
        let id: String
        let name: String
        let address: String
        let direct_address: String?
        let hops: Int
        let path: [String]
    }

    struct Candidate: Decodable, Identifiable {
        let via: String
        let name: String
        let address: String
        let kind: String
        var id: String { address }
    }

    struct Snapshot: Decodable {
        let candidates: [Candidate]?
        let enabled: Bool
        let name: String
        let nodes: [Node]
    }

    @ObservedObject var store: ServerSettingsStore
    let present: (HostEditorModel) -> Void
    @State private var snapshot: Snapshot?
    @State private var failure: String?
    @State private var busy = false
    @State private var revision = 0

    private var available: Bool {
        store.isConnected && store.transport.isLocal && store.supports("mesh.v1")
    }

    @MainActor
    private func refresh(_ enabled: Bool? = nil) async {
        guard available, !busy else { return }
        revision += 1
        let request = revision
        if enabled != nil { busy = true }
        defer { if request == revision { busy = false } }
        do {
            let method = enabled.map { $0 ? "mesh.enable" : "mesh.disable" } ?? "mesh.list"
            let result = try await store.decode(Snapshot.self, method)
            guard request == revision, available, !Task.isCancelled else { return }
            snapshot = result
            if enabled != nil || failure == SL("Could not update discovery. Try again.") { failure = nil }
        } catch {
            guard request == revision, available, !Task.isCancelled else { return }
            failure = SL(enabled == true ? "Cannot enable discovery. Check this server’s token." : "Could not update discovery. Try again.")
        }
    }

    var body: some View {
        Section(header: SSSectionHeader("Discovered Servers")) {
            if !store.supports("mesh.v1") {
                Text(SL("Update the local Fugue Server to use automatic discovery."))
                    .font(.caption).foregroundStyle(.secondary)
            } else if let status = snapshot {
                Toggle(isOn: Binding(get: { status.enabled }, set: { enabled in
                    Task { await refresh(enabled) }
                })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(SL("Automatically discover servers"))
                        Text(SL("Find servers through saved hosts and relay encrypted traffic. Each destination requires its own token."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.switch)
                .disabled(!available || busy)
                .accessibilityIdentifier("fugue-discovery-toggle")
                if status.enabled {
                    HStack {
                        Text(SL(format: "This device · %@    %d discovered", status.name, status.nodes.count))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        Spacer()
                        Button(SL("Refresh")) { Task { failure = nil; await refresh() } }
                            .controlSize(.small).disabled(!available || busy)
                    }
                    if status.nodes.isEmpty {
                        Text(SL("No servers discovered yet. Save an HTTP or HTTPS host with its token to get started."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(status.nodes.sorted { $0.hops < $1.hops }) { node in
                        row(node, in: status)
                    }
                    ForEach(status.candidates ?? []) { host in
                        if let source = status.nodes.first(where: { $0.id == host.via }) {
                            let via = store.remoteHosts.first(where: { $0.address == source.address || $0.address == source.direct_address })?.name ?? source.name
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(host.name).font(.body.weight(.medium)).lineLimit(1)
                                    Text(SL(format: "Saved on %@ · %@ · No forwarding route", via, host.kind.uppercased()))
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer(minLength: 8)
                                Button(SL("Connect…")) {
                                    present(HostEditorModel(name: host.name, address: host.address, authRequired: host.kind != "ssh"))
                                }
                                .controlSize(.small)
                                .disabled(!available || busy)
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
            } else if failure == nil {
                ProgressView().controlSize(.small)
            }
            if let failure {
                Label(failure, systemImage: "exclamationmark.circle.fill").font(.caption).foregroundStyle(.red)
            }
        }
        .task(id: available) {
            revision += 1
            busy = false
            guard available else { snapshot = nil; failure = nil; return }
            while !Task.isCancelled {
                await refresh()
                do { try await Task.sleep(nanoseconds: 3_000_000_000) } catch { return }
            }
        }
    }

    private func row(_ node: Node, in status: Snapshot) -> some View {
        let saved = store.remoteHosts.first { $0.address == node.address || $0.address == node.direct_address }
        let hops = node.hops == 1 ? SL("Direct") : SL(format: "%d hops", node.hops)
        func display(_ item: Node) -> String {
            if let host = store.remoteHosts.first(where: { $0.address == item.address || $0.address == item.direct_address }) {
                return host.name
            }
            if status.nodes.contains(where: { $0.id != item.id && $0.name == item.name }) {
                return "\(item.name) · \(item.id.prefix(6))"
            }
            return item.name
        }
        let route = node.hops == 1 ? node.name : node.path.compactMap { id in
            status.nodes.first { $0.id == id }.map(display)
        }.joined(separator: " → ")
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(display(node)).font(.body.weight(.medium)).lineLimit(1)
                Text("\(hops) · \(route)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            if let saved {
                Button(SL("Edit Host…")) { present(HostEditorModel(host: saved)) }
                    .controlSize(.small)
            } else {
                Button(SL("Connect…")) {
                    present(HostEditorModel(name: node.name, address: node.address, authRequired: true))
                }
                .buttonStyle(.borderedProminent).controlSize(.small)
                .accessibilityIdentifier("fugue-discovery-connect-\(node.id)")
            }
        }
        .padding(.vertical, 4)
        .disabled(!available || busy)
    }
}

private struct RelayMachinesSection: View {
    @ObservedObject var store: ServerSettingsStore
    let connect: (RelayNodeDTO, String) -> Void
    @Environment(\.serverSettingsHosting) private var hosting

    /// "Connected 2 hours ago · direct address available · https://relay/t/…", as the Terminal's row.
    static func subtitle(_ node: RelayNodeDTO, base: String, now: Date = Date()) -> String {
        var parts: [String] = []
        if let connectedAt = node.connectedAt, connectedAt > 0 {
            let formatter = RelativeDateTimeFormatter()
            formatter.locale = ServerSettingsLocalization.language.locale
            formatter.unitsStyle = .full
            let date = Date(timeIntervalSince1970: TimeInterval(connectedAt))
            parts.append(SL(format: "Connected %@", formatter.localizedString(for: min(date, now), relativeTo: now)))
        }
        if !node.directUrls.isEmpty { parts.append(SL("direct address available")) }
        parts.append(node.relayConnectURL(relayBaseURL: base))
        return parts.joined(separator: " · ")
    }

    var body: some View {
        Section(header: SSSectionHeader("Machines on the Relay")) {
            if let base = store.activeRelayBaseURL {
                HStack(spacing: 8) {
                    if let error = store.relayNodesError {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.caption)
                        Text(error).font(.caption).foregroundStyle(.red).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text(SL(format: "Other Fugue Servers on %@ (%d)", base, store.relayServers.count))
                            .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 8)
                    if store.loadingRelayNodes { ProgressView().controlSize(.small) }
                    Button { store.refreshRelayNodes() } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless).disabled(store.loadingRelayNodes)
                        .help(SL("Refresh online machines on relay"))
                        .accessibilityIdentifier("fugue-relay-nodes-refresh")
                }
                if store.relayServers.isEmpty, !store.loadingRelayNodes, store.relayNodesError == nil {
                    Text(SL("No other Fugue Server is on this relay yet. Connect another machine to the same relay (its Remote Hosts page, or fugue-server --relay on a server) and it appears here."))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else {
                    ForEach(store.relayServers) { node in
                        nodeRow(node, base: base)
                    }
                    Text(SL("Connecting asks for the machine's token: type it, or import the QR code its Remote Hosts page shows. It is never filled in from this list."))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text(SL("Connect to a relay above to see the other machines on it.")).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func nodeRow(_ node: RelayNodeDTO, base: String) -> some View {
        let saved = node.savedHost(relayBaseURL: base, among: store.remoteHosts)
        let added = saved != nil
        return HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.accentColor.opacity(0.12)).frame(width: 28, height: 28)
                Image(systemName: node.osSymbol).font(.system(size: 13, weight: .medium)).foregroundStyle(Color.accentColor)
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(node.name).font(.body.weight(.medium)).lineLimit(1)
                    SSBadge(text: node.prettyOS, color: .secondary)
                    if let version = node.serverVersion, !version.isEmpty { Text("v\(version)").font(.caption2).foregroundStyle(.secondary) }
                    if added { SSBadge(text: SL("Added"), color: .green) }
                }
                Text(Self.subtitle(node, base: base)).font(.system(size: 11)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            if !added {
                Button(SL("Connect…")) { connect(node, base) }
                    .buttonStyle(.borderedProminent).controlSize(.small)
                    .accessibilityIdentifier("fugue-relay-node-connect-\(node.tunnelId)")
            } else if let saved, let accessory = hosting.addedRelayMachineAccessory {
                accessory(node, saved)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - This machine

private struct PairingSection: View {
    @ObservedObject var store: ServerSettingsStore
    @State private var copied: String?
    @State private var revealLink = false

    var body: some View {
        Section(header: SSSectionHeader("Connect to This Mac")) {
            if let url = store.config?.mobile_pairing?.url, !url.isEmpty {
                HStack(alignment: .top, spacing: 14) {
                    if let qr = ServerSettingsQRCode.image(for: url, scale: 4) {
                        Image(nsImage: qr)
                            .interpolation(.none)
                            .resizable()
                            .frame(width: 132, height: 132)
                            .padding(8)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 8))
                            .accessibilityLabel(SL("Pairing QR code"))
                            .accessibilityIdentifier("fugue-this-mac-qr")
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text(SL("On another machine, open Settings › Remote Hosts › Add Remote Host and import this QR code, or paste the link. The link holds this Mac's token: share it only with machines you trust."))
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 4) {
                            Text(revealLink ? url : ServerSettingsQRCode.maskingToken(in: url))
                                .font(.system(size: 11, design: .monospaced)).lineLimit(3).truncationMode(.middle).textSelection(.enabled)
                                .accessibilityIdentifier("fugue-this-mac-link")
                            Button { revealLink.toggle() } label: { Image(systemName: revealLink ? "eye.slash" : "eye") }
                                .buttonStyle(.borderless).help(SL(revealLink ? "Hide Token" : "Show Token"))
                        }
                        HStack(spacing: 8) {
                            Button(copied == "link" ? SL("Copied") : SL("Copy Link")) { copy(url, as: "link") }.controlSize(.small)
                                .accessibilityIdentifier("fugue-this-mac-copy-link")
                            if let token = store.config?.inForce.auth_token, !token.isEmpty {
                                Button(copied == "token" ? SL("Copied") : SL("Copy Token")) { copy(token, as: "token") }.controlSize(.small)
                                    .accessibilityIdentifier("fugue-this-mac-copy-token")
                            }
                        }
                        Text(store.config?.mobile_pairing?.via == "relay" ? SL("Reachable through the relay above.") : SL("Reachable on this network (LAN access is on)."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            } else if store.config != nil {
                VStack(alignment: .leading, spacing: 8) {
                    Label(unavailableReason, systemImage: "network.slash").font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("fugue-this-mac-unreachable")
                    HStack(spacing: 8) {
                        if (store.config?.mobile_pairing?.reason ?? "loopback_only") == "loopback_only" {
                            Button(SL("Allow LAN Access")) { Task { await store.setServerConfig(["allow_lan": true]) } }
                                .controlSize(.small)
                                .help(SL("Fugue Server listens on every network interface; its token still guards it."))
                        }
                        if let token = store.config?.inForce.auth_token, !token.isEmpty {
                            Button(copied == "token" ? SL("Copied") : SL("Copy Token")) { copy(token, as: "token") }
                                .controlSize(.small)
                        }
                    }
                }
            } else {
                Text(SL("Reading Fugue Server's settings…")).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var unavailableReason: String {
        switch store.config?.mobile_pairing?.reason {
        case "no_lan_address":
            return SL("LAN access is on, but this Mac has no network address. Join a network or connect to a relay above.")
        case "no_listener":
            return SL("Fugue Server runs without its web port, so no other machine can connect to it.")
        default:
            if store.config?.inForce.relay_enabled == true, store.config?.relay?.state != "connected" {
                return SL("Other machines can connect once the relay above is connected. Until then Fugue Server listens on 127.0.0.1 only.")
            }
            return SL("Other machines cannot reach this Mac: Fugue Server listens on 127.0.0.1 only. Connect to a relay above, or allow LAN access.")
        }
    }

    private func copy(_ text: String, as what: String) {
        ssCopy(text)
        copied = what
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { if copied == what { copied = nil } }
    }
}
