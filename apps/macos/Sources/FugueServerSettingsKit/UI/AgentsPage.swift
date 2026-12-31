import FugueSettingsUI
import SwiftUI

/// Coding Agents: the Fugue skill, session hooks and status line the server installs for the agents
/// on its machine (`agent.integrations.status|install|uninstall`), as the Terminal's card shows them.
struct AgentsPage: View {
    @ObservedObject var store: ServerSettingsStore
    var openCommands: () -> Void = {}
    @Environment(\.serverSettingsHosting) private var hosting

    private var report: AgentIntegrationReportDTO? { store.integrations }
    private var busy: Bool { store.busy.contains(.agentIntegrations) }

    static func agentName(_ id: String) -> String {
        switch id {
        case "claude": return "Claude Code"
        case "codex": return "Codex"
        case "traex": return "TRAE"
        case "agy", "antigravity": return "Antigravity"
        case "cursor": return "Cursor"
        case "gemini": return "Gemini"
        case "grok": return "Grok"
        default: return id
        }
    }

    /// Opens Agent Commands.
    private var commandsRow: some View {
        Button(action: openCommands) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(SL("Agent Commands"))
                    Text(SL("Agents started with your own alias or script")).ssDetail()
                }
                Spacer(minLength: 8)
                Text(store.agentCommands.isEmpty ? SL("None registered") : SL(format: "%d registered", store.agentCommands.count)).ssDetail()
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("fugue-agent-commands-open")
    }

    var body: some View {
        SSCardSection(title: "Coding Agents") {
            if !store.supports(ServerSettingsFeature.agentLaunch) {
                SSCard { SSCardRow { Text(SL("This Fugue Server does not install agent integrations. Update it to manage them here.")).ssDetail() } }
            } else {
                SSCard {
                    // As the Terminal's row: the switch centred on the title and detail, below the
                    // agents' logos.
                    SSCardRow(vertical: 8) {
                        VStack(alignment: .leading, spacing: 8) {
                            if !SettingsAgentLogos.images.isEmpty { SettingsAgentLogoStrip() }
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(SL("Integrate with available agents"))
                                    Text(SL("Installs a Fugue skill and session hooks for supported agents, and connects to their status line to read usage limits")).ssDetail()
                                }
                                Spacer()
                                if busy || report == nil { ProgressView().controlSize(.small) }
                                Toggle(SL("Integrate with available agents"),
                                       isOn: Binding(get: { report?.enabled ?? false },
                                                     set: { value in Task { await store.setAgentIntegrations(install: value) } }))
                                    .labelsHidden().toggleStyle(SSSwitchToggleStyle()).controlSize(.mini)
                                    .disabled(busy || report == nil)
                                    .accessibilityIdentifier("fugue-agent-integrations-enabled")
                            }
                        }
                    }
                    if report?.enabled == true {
                        ForEach(report?.harnesses.filter(\.detected) ?? []) { agent in
                            SSCardRule()
                            SSCardRow {
                                HStack {
                                    Text(verbatim: Self.agentName(agent.id))
                                    Spacer()
                                    Text(agent.items.filter { $0.state != "unsupported" }
                                        .map { SL($0.kind.replacingOccurrences(of: "_", with: " ").capitalized + ": " + $0.state.capitalized) }
                                        .joined(separator: ServerSettingsLocalization.language == .simplifiedChinese ? "、" : ", "))
                                        .ssDetail()
                                }
                            }
                            .accessibilityIdentifier("fugue-agent-status-" + agent.id)
                        }
                    }
                    if store.supports(ServerSettingsFeature.agentCommands) {
                        SSCardRule()
                        SSCardRow { commandsRow }
                    }
                }
                Text(SL("Teach Claude Code, Codex, TRAE, Antigravity and Cursor how to use Fugue.")).ssFootnote().padding(.horizontal, 10)
                if report?.enabled == true {
                    SSCard {
                        SSToggleRow(title: "Let agents name tabs",
                                    subtitle: "Agents label the tab after the task they’re working on",
                                    isOn: Binding(get: { report?.sessionNaming ?? false },
                                                  set: { value in Task { await store.setAgentIntegrations(install: true, sessionNaming: value, statusLines: false) } }),
                                    identifier: "fugue-agent-session-naming", vertical: 10, disabled: busy)
                    }
                    .id("session-naming")
                    Text(SL("Changes apply to new agent sessions.")).ssFootnote().padding(.horizontal, 10)
                }
                if let accessory = hosting.codingAgentsAccessory { accessory() }
                if let report, report.harnesses.allSatisfy({ !$0.detected }) {
                    Text(SL("No supported agents were found.")).ssFootnote().padding(.horizontal, 10)
                }
                SSErrorText(text: store.errors[.agentIntegrations] ?? store.integrationsLeft)
                if report?.needsUpdate == true {
                    Button(SL("Update Integrations")) { Task { await store.setAgentIntegrations(install: true, sessionNaming: report?.sessionNaming) } }
                        .disabled(busy)
                        .accessibilityIdentifier("fugue-agent-integrations-update")
                }
            }
        }
    }
}
