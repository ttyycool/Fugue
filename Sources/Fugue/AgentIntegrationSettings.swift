import FugueCodingAgents
import SwiftUI

final class AgentIntegrationController: ObservableObject {
    let context: AgentIntegrationContext
    @Published private(set) var report: AgentIntegrationReport
    @Published private(set) var busy = false
    @Published private(set) var error: String?
    private var hasLoaded = false
    private var refreshInFlight = false
    private var mutationGeneration: UInt64 = 0
    var enabled: Bool { report.enabled }
    var needsUpdate: Bool { enabled && report.harnesses.filter { $0.detected }.contains { $0.items.contains { ["missing", "outdated"].contains($0.state) } } }
    /// This Mac's fugue-server, which installs the integrations when it can (`agent_launch.v1`);
    /// without one (Debug builds on local terminals, an older server) the Swift installer does.
    let server: () -> FugueServerClient?
    private var settingsObservation: NSObjectProtocol?
    init(_ context: AgentIntegrationContext, server: @escaping () -> FugueServerClient? = { FugueServerRuntime.shared }) {
        self.context = context; self.server = server; report = AgentIntegrationReport(scope: context.scope); refresh()
        // Another client (Fugue Agents, the menu-bar helper) installed or removed them: show it.
        FugueServerSettingsEvents.ensureStarted()
        settingsObservation = NotificationCenter.default.addObserver(
            forName: FugueServerSettingsEvents.didChangeNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let self, FugueServerSettingsEvents.change(in: note)?.area == ServerSettingsChange.agentIntegrations,
                  let client = note.object as? FugueServerClient, client === self.server() else { return }
            self.refresh()
        }
    }
    deinit {
        if let settingsObservation { NotificationCenter.default.removeObserver(settingsObservation) }
    }
    var sessionNaming: Bool { report.harnesses.contains { $0.session_naming } }
    func setSessionNaming(_ value: Bool) { guard enabled else { return }; perform(true, naming: value) }
    func refresh() { perform(nil) }
    func setEnabled(_ value: Bool) { perform(value) }
    private func perform(_ install: Bool?, naming: Bool? = nil) {
        let isMutation = install != nil
        if isMutation {
            guard !busy else { return }
            busy = true
            error = nil
            mutationGeneration &+= 1
        } else {
            guard !busy, !refreshInFlight else { return }
            refreshInFlight = true
            if !hasLoaded {
                busy = true
            }
        }
        let generation = mutationGeneration
        let context = context
        let server = server().flatMap { $0.supportsAgentLaunch ? $0 : nil }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let (result, message) = Self.run(install: install, naming: naming, context: context, server: server)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if !isMutation {
                    self.refreshInFlight = false
                    guard self.mutationGeneration == generation else { return }
                    self.hasLoaded = true
                    self.report = result
                    self.busy = false
                } else {
                    self.hasLoaded = true
                    self.report = result
                    self.error = message?.isEmpty == false ? message : nil
                    self.busy = false
                }
            }
        }
    }
    /// Installs or removes (`install`), else only reads, through `server` when given and the
    /// Swift installer otherwise or when the server fails. Returns the status and any problem.
    static func run(install: Bool?, naming: Bool?, context: AgentIntegrationContext, server: FugueServerClient?) -> (AgentIntegrationReport, String?) {
        func conflicts(_ change: AgentIntegrationReport) -> String {
            change.steps.filter { ["foreign", "unreadable"].contains($0.change) }.compactMap(\.reason).joined(separator: "\n")
        }
        if let server {
            do {
                if let install {
                    let change = try server.changeAgentIntegrations(context, install: install, sessionNaming: naming)
                    return (try server.agentIntegrationsStatus(context), conflicts(change))
                }
                return (try server.agentIntegrationsStatus(context), nil)
            } catch {
                // An unreachable server leaves the Swift installer to do it, as before C3.
            }
        }
        let installer = AgentIntegrationInstaller(context)
        do {
            if let install {
                let change = try installer.change(install: install, sessionNaming: naming)
                return (installer.status(), conflicts(change))
            }
            return (installer.status(), nil)
        } catch {
            return (installer.status(), error.localizedDescription)
        }
    }
    var snapshot: [String: Any] { ["enabled": enabled, "sessionNaming": sessionNaming, "busy": busy, "needsUpdate": needsUpdate, "error": error ?? "", "report": report.json] }
}

/// Settings › Integrations › Coding Agents, in the Terminal only: the tab label a coding agent
/// tab takes on /clear or /new (`SessionClearTabNamingPreference`). The shared page shows it
/// through `ServerSettingsHosting.codingAgentsAccessory`.
struct ResetTabNameOnSessionClearCard: View {
    @Environment(\.locale) private var interfaceLocale
    @ObservedObject var preferencesStore: WorkspacePreferencesStore

    private var previewText: String {
        SessionClearTabNaming.placeholderLabel(
            workspaceName: "Agent",
            agent: .claude,
            cwd: "/Projects/Fugue",
            template: preferencesStore.sessionClearTabNameTemplate
        )
    }

    private var canResetTemplate: Bool {
        let trimmed = preferencesStore.sessionClearTabNameTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed != SessionClearTabNamingPreference.defaultTemplate
    }

    var body: some View {
        SettingsCard {
            SettingsToggleRow(
                title: "Reset tab name on new session",
                subtitle: "Renames the tab using the template below on /clear or /new",
                isOn: Binding(
                    get: { preferencesStore.resetTabNameOnSessionClear },
                    set: { preferencesStore.resetTabNameOnSessionClear = $0 }
                ),
                identifier: "fugue-reset-tab-name-on-session-clear",
                vertical: 10
            )
            if preferencesStore.resetTabNameOnSessionClear {
                SettingsCardRule()
                SettingsCardRow(vertical: 10) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .center, spacing: 8) {
                            Text(L("Name template"))
                                .font(.system(size: 12))
                                .frame(minWidth: 92, alignment: .leading)
                            TextField(
                                SessionClearTabNamingPreference.defaultTemplate,
                                text: Binding(
                                    get: { preferencesStore.sessionClearTabNameTemplate },
                                    set: { preferencesStore.sessionClearTabNameTemplate = $0 }
                                )
                            )
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11.5, design: .monospaced))
                            .accessibilityIdentifier("fugue-session-clear-tab-name-template")
                            if canResetTemplate {
                                Button(L("Reset")) {
                                    preferencesStore.sessionClearTabNameTemplate = SessionClearTabNamingPreference.defaultTemplate
                                }
                                .controlSize(.small)
                                .accessibilityIdentifier("fugue-session-clear-tab-name-template-reset")
                            }
                        }
                        Text(L(format: "Preview: %@", previewText))
                            .settingsDetail()
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .accessibilityIdentifier("fugue-session-clear-tab-name-preview")
                        Text(L("Variables: {{group}} (workspace), {{agent}} (Claude/Codex/…), {{dir}} (folder). Leave blank for default."))
                            .settingsFootnote()
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }.id("session-clear-tab-naming")
    }
}
