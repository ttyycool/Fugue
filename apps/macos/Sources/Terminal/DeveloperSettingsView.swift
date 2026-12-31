import SwiftUI
import AppKit

struct DeveloperSettingsView: View {
    /// Redraws when the interface language changes (`L()` reads it outside SwiftUI).
    @Environment(\.locale) private var interfaceLocale
    @ObservedObject var model: WorkspaceModel
    @State private var expanded = false

    private var installation: DeveloperInstallation { DeveloperInstallation(endpoint: model.localControlEndpoint) }
    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 30) {
            SettingsCardSection(title: "Developer") {
                SettingsCard {
                    SettingsToggleRow(
                        title: "Developer Mode",
                        subtitle: "Expose settings for development and debugging.",
                        isOn: Binding(get: { model.developer.enabled }, set: { model.developer.enabled = $0 }),
                        identifier: "fugue-developer-enabled",
                        vertical: 6
                    )
                }
            }.id("developer-mode")

            if model.developer.enabled {
                SettingsCardSection(title: "App Version") {
                    SettingsCard {
                        SettingsCardRow {
                            HStack {
                                Text("Version")
                                Spacer()
                                Text(installation.version + " (" + installation.build + ")")
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }

                SettingsCardSection(title: "Fugue Installation") {
                    SettingsCard {
                        SettingsCardRow {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("Location")
                                    Text("Uses the command and PTY launcher included with this app.").settingsDetail()
                                }
                                Spacer()
                                Text("Included with Fugue.app").foregroundStyle(.secondary)
                            }
                        }
                        SettingsCardRule()
                        SettingsCardRow {
                            HStack {
                                Image(systemName: installation.cliReady && installation.helperReady ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                    .foregroundStyle(installation.cliReady && installation.helperReady ? Color.green : Color.orange)
                                Text(L(installation.cliReady && installation.helperReady ? "Included Fugue ready" : "Included tools unavailable"))
                                Spacer()
                                Button(L(expanded ? "Hide Details" : "Show Details")) { expanded.toggle() }
                                    .buttonStyle(.plain)
                                    .foregroundStyle(Color.accentColor)
                                    .accessibilityIdentifier("fugue-developer-details")
                            }
                        }
                        if expanded {
                            SettingsCardRule()
                            SettingsCardRow {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text(installation.details)
                                        .font(.system(size: 11, design: .monospaced))
                                        .textSelection(.enabled)
                                        .accessibilityIdentifier("fugue-developer-installation-text")
                                    Button("Copy Details") { copy(installation.details) }
                                        .accessibilityIdentifier("fugue-developer-copy-details")
                                }
                            }
                        }
                    }
                }.id("developer-installation")

                SettingsCardSection(title: "Local API") {
                    SettingsCard {
                        SettingsCardRow {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("Local API URL")
                                    Text(installation.endpoint.isEmpty ? L("Unavailable in this launch") : installation.endpoint)
                                        .settingsDetail()
                                        .textSelection(.enabled)
                                        .accessibilityIdentifier("fugue-developer-endpoint")
                                }
                                Spacer()
                                Button { copy(installation.endpoint) } label: { Image(systemName: "doc.on.doc") }
                                    .buttonStyle(.borderless)
                                    .disabled(installation.endpoint.isEmpty)
                                    .help("Copy local Fugue endpoint")
                                    .accessibilityLabel("Copy local Fugue endpoint")
                                    .accessibilityIdentifier("fugue-developer-copy-endpoint")
                            }
                        }
                    }
                }.id("developer-local-api")

                SettingsCardSection(title: "Experimental") {
                    SettingsCard {
                        SettingsToggleRow(
                            title: "Metal terminal renderer",
                            subtitle: "Accelerate terminal grid and glyph rendering on GPU using a Metal glyph atlas.",
                            isOn: Binding(get: { model.developer.metalTerminalRenderer }, set: { model.developer.metalTerminalRenderer = $0 }),
                            identifier: "fugue-developer-metal-renderer",
                            vertical: 10
                        )
                    }
                }.id("developer-experimental")
            }
        }
    }
}
