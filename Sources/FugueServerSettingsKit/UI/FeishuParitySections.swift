import AppKit
import SwiftUI

// The Feishu items the Terminal's Settings › Feishu have beside the bot, delivery and cards: the
// bot's permissions with the one-scan grant, the custom card footer script and the user OAuth for
// agents. Each acts on the server (`feishu.permissions.audit`, `feishu.registration.*` for the
// grant, the `bridge` settings and `feishu.card_footer.test`, `feishu.cli auth`).

// MARK: - Bot permissions

/// The one-scan permission grant for the connected bot: the server starts Feishu's device flow
/// for this app (`existing_app_id`), this shows its link as a QR code and polls; the server keeps
/// the bot and updates its secret if Feishu issued a new one, then the permissions are read again.
@MainActor
final class PermissionTopUpModel: ObservableObject {
    enum Phase: Equatable { case idle, starting, showing(String), finished(String, isError: Bool) }
    @Published var phase: Phase = .idle
    /// The line under the QR code while it waits for the scan (`FeishuLarkSwitch`).
    @Published var hint: String?
    private var task: Task<Void, Never>?

    var isActive: Bool {
        switch phase {
        case .starting, .showing: return true
        default: return false
        }
    }

    func start(store: ServerSettingsStore) {
        task?.cancel()
        phase = .starting
        hint = nil
        task = Task { [weak self] in
            do {
                let begun = try await store.beginPermissionTopUp()
                self?.phase = .showing(begun.url)
                var interval = max(1, begun.interval)
                var lark = FeishuLarkSwitch()
                while !Task.isCancelled {
                    try await Task.sleep(nanoseconds: UInt64(interval) * 1_000_000_000)
                    let reply = try await store.pollFeishuRegistration(id: begun.id)
                    if let hint = lark.hint(status: reply.status, brand: reply.brand) { self?.hint = hint }
                    switch reply.status {
                    case "pending": continue
                    case "slow_down": interval += 5
                    case "completed":
                        await store.auditFeishuPermissions()
                        let needs = store.permissionAudit?.needsAttention ?? false
                        self?.phase = .finished(needs
                            ? SL("Permissions updated; some scopes still need confirmation or admin approval in Feishu Console.")
                            : SL("Bot permissions updated and verified."), isError: false)
                        return
                    default:
                        self?.phase = .finished(reply.message ?? SL("Registration failed."), isError: true)
                        return
                    }
                }
            } catch is CancellationError {
            } catch {
                self?.phase = .finished(error.localizedDescription, isError: true)
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        phase = .idle
        hint = nil
    }

    deinit { task?.cancel() }
}

// MARK: - Custom card footer script

/// The "Custom card footer script" row of the Feishu card, as the Terminal draws it: the command
/// in a plain boxed field, the refresh seconds beside it, Apply while the draft differs, Test Script.
struct FeishuCardFooterScriptRow: View {
    @ObservedObject var store: ServerSettingsStore
    @State private var commandDraft: String?
    @State private var refreshDraft: String?
    @State private var testing = false
    @State private var testMessage: (text: String, isError: Bool)?

    private var savedCommand: String { (store.feishuConfig?.bridge["card_footer_extension_command"] as? String) ?? "" }
    private var savedRefresh: Int { (store.feishuConfig?.bridge["card_footer_extension_refresh_seconds"] as? NSNumber)?.intValue ?? 60 }
    private var command: String { commandDraft ?? savedCommand }
    private var dirty: Bool {
        (commandDraft != nil && commandDraft != savedCommand) || (refreshDraft.map { Self.refreshSeconds($0) != savedRefresh } ?? false)
    }

    /// The refresh interval as it is saved, as the Terminal's field takes it: 10 seconds to an
    /// hour, and 60 for anything that is not a number.
    static func refreshSeconds(_ text: String) -> Int {
        min(3_600, max(10, Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 60))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(SL("Custom card footer script"))
                Text(SL("Run a local script in the background and append its output (1–4 lines or {\"segments\":[…]}) to Feishu card footers. Receives FUGUE_FEISHU_AGENT, SESSION_ID, CWD, MODEL, CTX_PCT, and ELAPSED_SEC."))
                    .ssDetail()
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 6) {
                SettingsBoxedField {
                    TextField("~/.fugue/scripts/card-footer.sh", text: Binding(get: { command }, set: { commandDraft = $0 }))
                        .textFieldStyle(.plain)
                        .font(.system(size: 12, design: .monospaced))
                        .onSubmit(apply)
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .accessibilityIdentifier("fugue-feishu-footer-extension-cmd")
                }

                Text(SL("Refresh (s)"))
                    .ssDetail()

                SettingsBoxedField {
                    TextField("60", text: Binding(get: { refreshDraft ?? String(savedRefresh) }, set: { refreshDraft = $0 }))
                        .textFieldStyle(.plain)
                        .multilineTextAlignment(.trailing)
                        .font(.system(size: 12, design: .monospaced))
                        .onSubmit(apply)
                        .accessibilityIdentifier("fugue-feishu-footer-extension-refresh")
                        .padding(.horizontal, 8)
                        .frame(width: 52, height: 24, alignment: .trailing)
                }
            }

            HStack(spacing: 8) {
                if dirty {
                    Button(SL("Apply"), action: apply)
                        .controlSize(.small)
                        .accessibilityIdentifier("fugue-feishu-footer-extension-apply")
                }
                let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
                Button(testing ? SL("Testing…") : SL("Test Script")) { test(trimmed) }
                    .controlSize(.small)
                    .disabled(trimmed.isEmpty || testing)
                    .accessibilityIdentifier("fugue-feishu-footer-extension-test")
                if let testMessage {
                    Text(testMessage.text)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(testMessage.isError ? Color.red : Color.secondary)
                        .lineLimit(2)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("fugue-feishu-footer-extension-preview")
                }
            }
        }
        .padding(10)
    }

    private func apply() {
        var bridge: [String: Any] = [:]
        if let commandDraft, commandDraft != savedCommand {
            bridge["card_footer_extension_command"] = commandDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let refreshDraft, Self.refreshSeconds(refreshDraft) != savedRefresh {
            bridge["card_footer_extension_refresh_seconds"] = Self.refreshSeconds(refreshDraft)
        }
        guard !bridge.isEmpty else { commandDraft = nil; refreshDraft = nil; return }
        Task {
            if await store.patchFeishu(["bridge": bridge]) { commandDraft = nil; refreshDraft = nil }
        }
    }

    private func test(_ command: String) {
        if dirty { apply() }
        testing = true
        testMessage = nil
        Task {
            let result = await store.testCardFooterScript(command)
            testing = false
            if let segments = result.segments {
                testMessage = (segments.isEmpty ? SL("Script returned no segments.") : segments.joined(separator: " · "), false)
            } else {
                testMessage = (result.message ?? SL("Script failed or timed out."), true)
            }
        }
    }
}

// MARK: - User OAuth for agents

/// The "User OAuth for Agents" rows of the Feishu card, as the Terminal draws them.
struct FeishuUserOAuthSection: View {
    @ObservedObject var store: ServerSettingsStore
    @State private var feedback: FeishuUserOAuthFeedback?
    @State private var working: String?
    @State private var copied = false

    var body: some View {
        let status = store.userOAuth
        let active = status?.authorized ?? false
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(SL("User OAuth for Agents"))
                    Text(SL("Host your Feishu user token in Fugue so agents create docs and call user-scoped APIs as you, with automatic keepalive refresh."))
                        .ssDetail()
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                HStack(spacing: 5) {
                    Circle()
                        .fill(active ? Color.green : Color.secondary.opacity(0.45))
                        .frame(width: 7, height: 7)
                    Text(SL(active ? "Authorized" : "Not Authorized"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .accessibilityIdentifier("fugue-feishu-user-oauth-status")
            }

            if let status, active {
                Text(SL(format: "%@ · %d scopes · Token expires %@ · Refresh expires %@",
                        status.user ?? "", status.scopeCount, Self.format(status.expiresAt), Self.format(status.refreshExpiresAt)))
                    .ssDetail()
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("fugue-feishu-user-oauth-account")
            }

            HStack(spacing: 6) {
                Text(SL("Redirect URI"))
                    .ssDetail()
                Text(redirectURI)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Spacer()
                Button(copied ? SL("Copied") : SL("Copy")) {
                    ssCopy(redirectURI)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                }
                .controlSize(.small)
                .accessibilityIdentifier("fugue-feishu-user-oauth-copy-redirect")
            }

            HStack(spacing: 8) {
                Button(SL(active ? "Re-authorize" : "Authorize")) { run("login", force: active) }
                    .controlSize(.small)
                    .disabled(working != nil)
                    .accessibilityIdentifier("fugue-feishu-user-oauth-authorize")
                if active {
                    Button(working == "refresh" ? SL("Refreshing…") : SL("Refresh")) { run("refresh") }
                        .controlSize(.small)
                        .disabled(working != nil)
                        .accessibilityIdentifier("fugue-feishu-user-oauth-refresh")
                    Button(SL("Revoke")) { run("revoke") }
                        .controlSize(.small)
                        .disabled(working != nil)
                        .accessibilityIdentifier("fugue-feishu-user-oauth-revoke")
                }
            }

            if let feedback {
                Text(feedback.message)
                    .font(.system(size: 11))
                    .foregroundStyle(feedback.isError ? Color.red : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("fugue-feishu-user-oauth-feedback")
            }
        }
        .padding(10)
    }

    /// The server's redirect URI; before it answers, the one its port gives.
    private var redirectURI: String {
        if let uri = store.userOAuth?.redirectURI, !uri.isEmpty { return uri }
        let port = (store.feishuConfig?.bridge["user_oauth_callback_port"] as? NSNumber)?.intValue ?? 14580
        return "http://127.0.0.1:\(port)/oauth/feishu/callback"
    }

    private func run(_ action: String, force: Bool = false) {
        working = action
        feedback = nil
        Task {
            feedback = await store.userOAuthAction(action, force: force) { NSWorkspace.shared.open($0) }
            working = nil
        }
    }

    static func format(_ date: Date?) -> String {
        guard let date else { return "—" }
        // In the Mac's own date format (its region), as the Terminal shows these.
        return DateFormatter.localizedString(from: date, dateStyle: .short, timeStyle: .short)
    }
}

private extension PersonalSendLogin {
    var expiryLabel: String {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = iso.date(from: expiresAt) ?? ISO8601DateFormatter().date(from: expiresAt) else { return expiresAt }
        return DateFormatter.localizedString(from: date, dateStyle: .none, timeStyle: .medium)
    }
}

/// Visible only after the owner opts in. Never reuse the agent OAuth status or grant.
struct FeishuSendAsUserSection: View {
    @ObservedObject var store: ServerSettingsStore
    @State private var account: FeishuUserOAuthStatus?
    @State private var audit: FeishuPermissionAudit?
    @State private var feedback: String?
    @State private var working = false

    @State private var footerDraft: String?
    @State private var providers: [FeishuSendAsUserProviderDTO] = []
    @State private var login: PersonalSendLogin?
    @State private var statusNote: String?

    private var supportsPlugins: Bool { store.supports(ServerSettingsFeature.feishuSendAsUserPlugins) }
    private var selected: String {
        let raw = store.feishuConfig?.bridge["send_as_user_provider"] as? String ?? ""
        return raw.isEmpty || !supportsPlugins ? "builtin:openapi" : raw
    }
    private var plugins: [FeishuSendAsUserProviderDTO] { providers.filter { $0.valid && $0.id.hasPrefix("plugin:") } }
    private var plugin: FeishuSendAsUserProviderDTO? { plugins.first { $0.id == selected } }
    private var external: Bool { selected != "builtin:openapi" }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if store.supports(ServerSettingsFeature.feishuSendAsUserFooter) {
                footerField
            }
            if supportsPlugins && (external || !plugins.isEmpty) {
                Picker(SL("Delivery Provider"), selection: Binding(get: { selected }, set: select)) {
                    Text(SL("Feishu OpenAPI (Built-in)")).tag("builtin:openapi")
                    ForEach(plugins) { provider in Text(verbatim: provider.name).tag(provider.id) }
                    if external && plugin == nil {
                        Text(verbatim: selected + " · " + SL("Unavailable")).tag(selected)
                    }
                }
                .controlSize(.small)
                .disabled(working || store.busy.contains(.feishu))
                .accessibilityIdentifier("fugue-feishu-user-send-provider")
            }
            if external {
                pluginControls
            } else {
                openAPIControls
            }
            if let feedback { Text(feedback).ssDetail().fixedSize(horizontal: false, vertical: true) }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
        .task(id: supportsPlugins) { providers = (try? await store.loadSendAsUserProviders()) ?? [] }
        .task(id: selected) {
            account = nil
            audit = nil
            statusNote = nil
            login = nil
            await update("status")
        }
        .task(id: login?.id) { if let login { await poll(login) } }
        .onChange(of: store.feishuStatus?.user_oauth_revision) { _, _ in if login == nil { run("status") } }
        .onDisappear { cancelLogin() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            run("status")
        }
    }

    private var savedFooter: String { store.feishuConfig?.bridge["send_as_user_footer"] as? String ?? "" }

    private var footerField: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(SL("Fixed message suffix"))
            Text(SL("Added to every message sent as you. Leave blank to disable. Up to 200 UTF-8 bytes."))
                .ssDetail().fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                SettingsBoxedField {
                    TextField(SL("🤖 Sent by AI, for reference only"), text: Binding(
                        get: { footerDraft ?? savedFooter },
                        set: { footerDraft = $0 == savedFooter ? nil : $0 }
                    ))
                    .textFieldStyle(.plain)
                    .onSubmit(applyFooter)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .accessibilityLabel(SL("Fixed message suffix"))
                    .accessibilityIdentifier("fugue-feishu-user-send-footer")
                }
                if footerDraft != nil {
                    Button(SL("Apply"), action: applyFooter)
                        .controlSize(.small)
                        .accessibilityIdentifier("fugue-feishu-user-send-footer-apply")
                }
            }
            .disabled(store.busy.contains(.feishu))
        }
    }

    private func applyFooter() {
        guard let draft = footerDraft else { return }
        Task {
            if await store.setFeishuBridge("send_as_user_footer", draft.trimmingCharacters(in: .whitespacesAndNewlines)),
               footerDraft == draft {
                footerDraft = nil
            }
        }
    }

    @ViewBuilder private var openAPIControls: some View {
        let active = account?.authorized == true
        Text(SL("Grant both user permissions, enable offline_access and token refresh, then authorize separately. On Lark, check availability first."))
            .ssDetail().fixedSize(horizontal: false, vertical: true)
        HStack(spacing: 8) {
            ForEach(["im:message", "im:message.send_as_user"], id: \.self) { scope in
                if let config = store.feishuConfig,
                   let url = FeishuScopes.consoleURL(domain: config.domain, appID: config.appID, scope: scope, user: true) {
                    Link(scope, destination: url)
                        .font(.system(size: 11, design: .monospaced))
                }
            }
        }
        Text(auditText).ssDetail().fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("fugue-feishu-user-send-scopes")
        if let account, account.user != nil {
            Text(SL(format: "%@ · %d scopes · Token expires %@ · Refresh expires %@",
                    account.user ?? "", account.scopeCount, FeishuUserOAuthSection.format(account.expiresAt),
                    FeishuUserOAuthSection.format(account.refreshExpiresAt)))
                .ssDetail().fixedSize(horizontal: false, vertical: true)
        } else {
            Text(SL("Not Authorized")).ssDetail()
        }
        HStack(spacing: 8) {
            Button(active ? SL("Re-authorize") : SL("Authorize Send-as-Me")) { run("login", force: active) }
                .accessibilityIdentifier("fugue-feishu-user-send-authorize")
            Button(SL("Refresh")) { run("status", probe: true) }
            if account?.user != nil {
                Button(SL("Revoke")) { run("revoke") }
                    .accessibilityIdentifier("fugue-feishu-user-send-revoke")
            }
        }
        .controlSize(.small)
        .disabled(working || store.busy.contains(.feishu))
    }

    @ViewBuilder private var pluginControls: some View {
        if let warning = plugin?.warning, !warning.isEmpty {
            Label(warning, systemImage: "exclamationmark.triangle")
                .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        }
        Text(verbatim: account?.user ?? SL("Not Authorized")).ssDetail().textSelection(.enabled)
        if let statusNote {
            Text(verbatim: statusNote).ssDetail().fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("fugue-feishu-user-send-status-note")
        }
        if let login {
            HStack(alignment: .top, spacing: 12) {
                if let image = ServerSettingsQRCode.image(for: login.qrContent, dimension: 144) {
                    SettingsQRTile(image: image, side: 144)
                        .accessibilityIdentifier("fugue-feishu-user-send-qr")
                }
                VStack(alignment: .leading, spacing: 6) {
                    if let hint = login.hint { Text(verbatim: hint).ssDetail() }
                    Text(SL("Expires") + " · " + login.expiryLabel).ssDetail()
                    if login.dmCardSent { Text(SL("QR sent to your bot DM.")).ssDetail() }
                    Button(SL("Cancel")) { cancelLogin() }
                        .accessibilityIdentifier("fugue-feishu-user-send-cancel")
                }
            }
        }
        HStack(spacing: 8) {
            if plugin?.auth_methods?.contains("qr") == true {
                if login == nil {
                    Button(SL("Sign In")) { run("login", force: account?.authorized == true) }
                        .accessibilityIdentifier("fugue-feishu-user-send-sign-in")
                }
                if login?.dmCardSent != true {
                    Button(SL("Send QR to Bot DM")) {
                        Task {
                            if let login {
                                self.login = nil
                                try? await store.cancelPersonalSendLogin(login.id)
                            }
                            await update("login", force: true, deliverDM: true)
                        }
                    }
                }
            }
            if login == nil {
                Button(SL("Refresh")) { run("status", probe: true) }
                    .accessibilityIdentifier("fugue-feishu-user-send-refresh")
                if account?.authorized == true { Button(SL("Revoke")) { run("revoke") } }
            }
        }
        .controlSize(.small)
        .disabled(working || store.busy.contains(.feishu))
    }

    private func select(_ id: String) {
        guard id != selected else { return }
        cancelLogin()
        Task { await store.setFeishuBridge("send_as_user_provider", id) }
    }

    private func cancelLogin() {
        guard let login else { return }
        self.login = nil
        Task { try? await store.cancelPersonalSendLogin(login.id) }
    }

    private func poll(_ current: PersonalSendLogin) async {
        do {
            while !Task.isCancelled {
                try await Task.sleep(for: .milliseconds(current.pollIntervalMs))
                let status = try await store.pollPersonalSendLogin(current.id)
                guard !Task.isCancelled, login?.id == current.id else { return }
                if status == "pending" || status == "scanned" { continue }
                login = nil
                await update("status")
                if status == "expired" { feedback = SL("Sign-in expired") }
                if status == "failed" { feedback = SL("Sign-in failed") }
                return
            }
        } catch {
            guard !Task.isCancelled, login?.id == current.id else { return }
            login = nil
            feedback = error.localizedDescription
        }
    }

    private var auditText: String {
        switch audit?.status {
        case "complete": return SL("Both user permissions are enabled.")
        case "missing": return SL("Missing user permissions") + " · " + (audit?.missing.joined(separator: ", ") ?? "")
        default: return SL("Check user permissions in the developer console.")
        }
    }

    private func run(_ action: String, force: Bool = false, probe: Bool = false) {
        Task { await update(action, force: force, probe: probe) }
    }

    private func update(_ action: String, force: Bool = false, deliverDM: Bool = false, probe: Bool = false) async {
        guard !working, login == nil else { return }
        let provider = selected
        working = true
        defer { working = false }
        feedback = nil
        do {
            let result = try await store.personalSendAuthorization(action, force: force, deliverDM: deliverDM, probe: probe)
            guard provider == selected else { return }
            statusNote = result.statusNote
            if let next = result.login {
                login = next
                return
            }
            if let url = result.consent, url.scheme == "https" {
                NSWorkspace.shared.open(url)
                feedback = SL("Opened Feishu authorization in your browser. Complete consent to finish.")
            } else {
                account = result.account
                if action == "status" { audit = result.audit }
            }
        } catch {
            feedback = error.localizedDescription
        }
    }
}
