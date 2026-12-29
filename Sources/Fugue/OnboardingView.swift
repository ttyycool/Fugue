import AppKit
import SwiftUI
import FugueControlProtocol

/// Open Onboarding Session… (Build 1758 `client.onboarding`): a session named
/// "Onboarding" whose "Welcome, <name>" tab shows a guided pane — appearance,
/// integrations and permissions, configuration migration and key hints.
struct OnboardingView: View {
    @ObservedObject var model: WorkspaceModel
    @State private var step: Int
    init(model: WorkspaceModel, step: Int = 0) { self.model = model; _step = State(initialValue: step) }
    @State private var migrationAgent: String?
    @State private var copiedPrompt = false
    /// The server's permission report (`server.permissions`), read when the step shows.
    @State private var permissionsBadge: String?
    private var theme: TerminalTheme { TerminalTheme(dark: model.dark, theme: model.theme, interface: model.interfaceAppearance) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                if let icon = AppIconChoice.dynamic.resolved(dark: model.dark).image { Image(nsImage: icon).resizable().frame(width: 16, height: 16) }
                Text("Get Started with Fugue").font(.system(size: 13))
                Spacer()
            }.padding(.horizontal, 12).frame(height: 36)
            // Center each step vertically and size its card per step.
            GeometryReader { geometry in
                ScrollView {
                    Group {
                        switch step {
                        case 0: welcome.frame(maxWidth: 480)
                        case 1: appearance.frame(maxWidth: 480)
                        case 2: integrations.frame(maxWidth: 480)
                        case 3: migration.frame(maxWidth: 544)
                        default: done.frame(maxWidth: 480)
                        }
                    }
                    .padding(.vertical, 40)
                    .frame(maxWidth: .infinity, minHeight: geometry.size.height)
                }
            }
        }
        .background(theme.background)
        .tint(theme.accentSolid)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Get Started with Fugue")
        .accessibilityIdentifier("fugue-onboarding")
    }

    private func header(_ icon: AnyView, _ title: String, _ subtitle: String) -> some View {
        VStack(spacing: 10) {
            icon.frame(height: 64)
            Text(title).font(.system(size: 26, weight: .bold)).multilineTextAlignment(.center)
            Text(subtitle).font(.system(size: 15)).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }.padding(.bottom, 20)
    }
    private func settingsIcon(_ name: String) -> AnyView {
        AnyView(Group { if let image = SettingsArt.image(name, dark: model.dark) { Image(nsImage: image).resizable().scaledToFit().frame(width: 60, height: 60) } })
    }
    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content().padding(18).frame(maxWidth: .infinity)
            .background(RoundedRectangle(cornerRadius: 14).fill(Color.primary.opacity(0.04)))
    }
    private func navigation(continueEnabled: Bool = true, _ next: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Button { withAnimation { step -= 1 } } label: {
                Image(systemName: "arrow.left").font(.system(size: 12, weight: .semibold)).frame(width: 30, height: 30)
                    .background(Circle().fill(Color.accentColor.opacity(0.15)))
            }.buttonStyle(.plain).foregroundStyle(.tint).accessibilityLabel("Back")
            primaryButton("Continue", arrow: true, enabled: continueEnabled, action: next)
        }.padding(.top, 18)
    }
    private func primaryButton(_ title: String, arrow: Bool = false, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) { Text(title); if arrow { Image(systemName: "arrow.right") } }
                .font(.system(size: 14, weight: .semibold)).padding(.horizontal, 14).frame(height: 28)
                .foregroundStyle(enabled ? theme.accentOnSolid : theme.accentSolid.opacity(0.6))
                .background(Capsule().fill(enabled ? theme.accentSolid : theme.accentSolid.opacity(0.15)))
        }.buttonStyle(.plain).disabled(!enabled).accessibilityLabel(title)
    }

    private var welcome: some View {
        VStack(spacing: 14) {
            if let icon = AppIconChoice.dynamic.resolved(dark: model.dark).image { Image(nsImage: icon).resizable().frame(width: 140, height: 140) }
            Text("Get Started with Fugue").font(.system(size: 32, weight: .bold))
            Text("Take a moment to customize Fugue's appearance, set up permissions, and optionally migrate your own configuration.")
                .font(.system(size: 15)).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 440)
            primaryButton("Continue", arrow: true) { withAnimation { step = 1 } }.padding(.top, 8)
            Button("Skip for now") { model.finishOnboarding() }.buttonStyle(.plain).foregroundStyle(.tint).font(.system(size: 13))
        }
    }

    private var appearance: some View {
        VStack(spacing: 0) {
            header(AnyView(HStack(spacing: -16) {
                settingsIcon("SettingsIconInterface")
                Image(systemName: "paintpalette.fill").symbolRenderingMode(.multicolor).font(.system(size: 30)).frame(width: 48, height: 48)
                    .background(RoundedRectangle(cornerRadius: 12).fill(LinearGradient(colors: [.pink, .orange, .purple], startPoint: .topTrailing, endPoint: .bottomLeading)))
                    .rotationEffect(.degrees(8)).offset(y: 4)
            }), "Customize the look and feel of Fugue", "Choose a color scheme, style, preferred tab layout and theme.")
            card {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .top, spacing: 14) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Color scheme").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                            HStack(spacing: 8) { ForEach(WorkspaceColorScheme.allCases, id: \.self) { value in
                                SettingsChoiceCard(label: value.rawValue.capitalized, selected: model.colorScheme == value, kind: .scheme(value), dark: model.dark) { model.colorScheme = value }
                            } }
                        }
                        Divider()
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Interface style").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                            HStack(spacing: 8) { ForEach(WorkspaceInterfaceAppearance.Style.allCases, id: \.self) { value in
                                SettingsChoiceCard(label: value.label, selected: model.interfaceAppearance.style == value, kind: .style(value), dark: model.dark) { model.interfaceAppearance.style = value }
                            } }
                        }
                    }.fixedSize(horizontal: false, vertical: true)
                    Divider()
                    Text("Tab style").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                    HStack(spacing: 10) {
                        ForEach(WorkspaceTabStyle.allCases, id: \.self) { style in
                            Button { model.tabStyle = style } label: {
                                VStack(spacing: 6) {
                                    TabStylePreview(style: style, dark: model.dark).frame(maxWidth: .infinity).frame(height: 68)
                                        .clipShape(RoundedRectangle(cornerRadius: 12))
                                        .overlay { if model.tabStyle == style { RoundedRectangle(cornerRadius: 14).strokeBorder(.tint, lineWidth: 2.5).padding(-3) } }
                                    Text(L(style.label)).font(.system(size: 11, weight: model.tabStyle == style ? .semibold : .regular))
                                        .foregroundStyle(model.tabStyle == style ? .primary : .secondary)
                                }
                            }.buttonStyle(.plain).accessibilityLabel(style.label).accessibilityValue(model.tabStyle == style ? "Selected" : "Not selected")
                        }
                    }
                    Divider()
                    WorkspaceThemePicker(label: "Built-in themes", appearance: model.dark ? "dark" : "light",
                                         selection: model.dark ? $model.themeSelection.dark : $model.themeSelection.light,
                                         extendedPalette: model.dark ? $model.themeSelection.darkExtendedPalette : $model.themeSelection.lightExtendedPalette,
                                         themes: model.availableThemes, active: false, compact: true)
                        .accessibilityLabel("Theme")
                }
            }
            navigation { withAnimation { step = 2 } }
        }
    }

    private var integrations: some View {
        VStack(spacing: 0) {
            header(settingsIcon("SettingsIconIntegrations"), "Integrations & Permissions", "Install the Fugue skill and grant permission to let agents use Fugue.")
            card {
                HStack(alignment: .top, spacing: 0) {
                    column(icon: AnyView(AgentLogoGrid()), title: "Fugue Agent Skill", badge: "Recommended", filled: true,
                           detail: "Install to give your agents the ability to fully drive Fugue.", button: model.agentIntegrations?.enabled == true ? "Installed" : "Install",
                           help: "Runs fugue skill setup for every agent on this Mac.") {
                        model.agentIntegrations?.setEnabled(true)
                    }
                    Divider()
                    column(icon: AnyView(Image(systemName: "hand.raised.fill").font(.system(size: 22)).foregroundStyle(.white).frame(width: 42, height: 42)
                        .background(RoundedRectangle(cornerRadius: 10).fill(LinearGradient(colors: [Color(red: 0.2, green: 0.6, blue: 1), Color(red: 0.05, green: 0.4, blue: 0.95)], startPoint: .top, endPoint: .bottom)))),
                           title: "System Permissions", badge: L(permissionsBadge ?? (CGPreflightScreenCaptureAccess() ? "Some granted" : "None granted yet")), filled: false,
                           detail: "Grant system permissions for a seamless Fugue experience.", button: "Grant…", help: nil) {
                        SystemPermissionsWindow.show()
                    }
                }.fixedSize(horizontal: false, vertical: true)
            }
            navigation { withAnimation { step = 3 } }
        }
        .task {
            // Programs in terminals get the server's permissions ("Fugue Server"), not this app's.
            while !Task.isCancelled {
                let client = FugueServerRuntime.shared
                let report = await Task.detached { client?.serverPermissions() }.value
                permissionsBadge = OnboardingPermissionsBadge.text(report: report, localScreenCapture: { CGPreflightScreenCaptureAccess() })
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }
    private func column(icon: AnyView, title: String, badge: String, filled: Bool, detail: String, button: String, help: String?, action: @escaping () -> Void) -> some View {
        VStack(spacing: 8) {
            icon.frame(height: 42)
            Text(title).font(.system(size: 15, weight: .semibold))
            Text(badge).font(.system(size: 10, weight: .semibold)).padding(.horizontal, 7).padding(.vertical, 2)
                .foregroundStyle(filled ? Color.white : Color.secondary)
                .background(Capsule().fill(filled ? Color.secondary : Color.clear))
                .overlay(Capsule().strokeBorder(Color.secondary.opacity(filled ? 0 : 0.6), lineWidth: 1))
            Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 170)
            Button(action: action) {
                Text(button).font(.system(size: 13)).padding(.horizontal, 12).frame(height: 24).background(Capsule().fill(Color.accentColor.opacity(0.15)))
            }.buttonStyle(.plain).foregroundStyle(.tint).help(help ?? "").padding(.top, 6)
        }.frame(maxWidth: .infinity)
    }

    private static let agents: [(id: String, title: String, background: Color, foreground: Color)] = [
        ("claude", "Claude Code", Color(red: 0.91, green: 0.41, blue: 0.24), .white), ("codex", "Codex", .white, .black)
    ]
    private var migrationPrompt: String {
        OnboardingSession.prompt(sources: OnboardingSession.detected(), config: ShortcutController.defaultConfigurationURL())
    }
    private var migration: some View {
        VStack(spacing: 0) {
            header(AnyView(HStack(spacing: 3) { ForEach(0..<2, id: \.self) { _ in Circle().frame(width: 4, height: 4) }; Image(systemName: "arrow.right").font(.system(size: 24, weight: .bold)) }
                .foregroundStyle(.white).frame(width: 60, height: 60)
                .background(RoundedRectangle(cornerRadius: 14).fill(LinearGradient(colors: [.orange, .pink, .purple, .cyan], startPoint: .topTrailing, endPoint: .bottomLeading)))),
                   "Migrate your config to Fugue", "Choose your agent to find and migrate your config to Fugue.")
            card {
                VStack(spacing: 14) {
                    HStack(alignment: .top, spacing: 12) {
                        ForEach(Self.agents, id: \.id) { agent in agentTile(agent) }
                        Divider().frame(height: 66)
                        tile(id: "skip", title: "Skip migration", background: Color.primary.opacity(0.03), foreground: .secondary, symbol: "nosign")
                    }
                    Text("The selected agent will bring over any key bindings from other terminal applications like Ghostty and iTerm2, and programs like tmux and Herdr. Themes, fonts, and other settings aren't currently migrated.")
                        .font(.system(size: 12)).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 420)
                    Button {
                        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(migrationPrompt, forType: .string); copiedPrompt = true
                    } label: {
                        Label(copiedPrompt ? "Copied" : "Copy Prompt", systemImage: "doc.on.clipboard").font(.system(size: 13)).padding(.horizontal, 10).frame(height: 24)
                            .background(Capsule().fill(Color.primary.opacity(0.06)))
                    }.buttonStyle(.plain)
                }
            }
            navigation(continueEnabled: migrationAgent != nil) {
                if let agent = migrationAgent, agent != "skip" { model.startMigration(agent: agent, prompt: migrationPrompt) }
                withAnimation { step = 4 }
            }
        }
    }
    private func agentTile(_ agent: (id: String, title: String, background: Color, foreground: Color)) -> some View {
        tile(id: agent.id, title: agent.title, background: agent.background, foreground: agent.foreground, symbol: nil)
    }
    private func tile(id: String, title: String, background: Color, foreground: Color, symbol: String?) -> some View {
        Button { migrationAgent = id } label: {
            VStack(spacing: 7) {
                Group {
                    if let symbol { Image(systemName: symbol).font(.system(size: 26)) }
                    else if let definition = ProgramIconCatalog.glyphs.first(where: { $0.id == id }), let glyph = ProgramIconCatalog.glyph(definition) {
                        Image(nsImage: glyph).renderingMode(.template).resizable().scaledToFit().frame(width: 30, height: 30)
                    }
                }
                .foregroundStyle(foreground).frame(width: 86, height: 66)
                .background(RoundedRectangle(cornerRadius: 12).fill(background))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(migrationAgent == id ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.primary.opacity(0.1)), lineWidth: migrationAgent == id ? 2.5 : 1))
                Text(title).font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }.buttonStyle(.plain).accessibilityLabel(title).accessibilityValue(migrationAgent == id ? "Selected" : "Not selected")
    }

    private var done: some View {
        let keys = [("Command palette", "palette", "⇧⌘P"), ("Switch session", "changeSession", "⌘K"), ("Split pane", "splitBestFit", "⌘↩")]
        return VStack(spacing: 0) {
            VStack(spacing: 10) {
                ZStack(alignment: .bottomTrailing) {
                    if let icon = AppIconChoice.dynamic.resolved(dark: model.dark).image { Image(nsImage: icon).resizable().frame(width: 110, height: 110) }
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 30)).symbolRenderingMode(.palette).foregroundStyle(.white, .green)
                }
                Text("You're all set").font(.system(size: 26, weight: .bold))
                Text("A few keys worth knowing, from your keymap.").font(.system(size: 15)).foregroundStyle(.secondary)
            }.padding(.bottom, 20)
            VStack(spacing: 0) {
                ForEach(Array(keys.enumerated()), id: \.offset) { index, entry in
                    HStack {
                        Text(entry.0).font(.system(size: 13))
                        Spacer()
                        let stroke = model.shortcutController?.sequence(for: entry.1).first?.label ?? entry.2
                        HStack(spacing: 4) { ForEach(Array(stroke.map(String.init).enumerated()), id: \.offset) { _, key in
                            Text(key).font(.system(size: 11, weight: .medium)).frame(minWidth: 22, minHeight: 20)
                                .background(RoundedRectangle(cornerRadius: 5).fill(Color(nsColor: .textBackgroundColor)))
                                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
                        } }
                    }.padding(.horizontal, 14).frame(height: 44)
                    if index + 1 < keys.count { Divider().padding(.horizontal, 14) }
                }
            }.frame(maxWidth: 400).background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.04)))
            primaryButton("Start Using Fugue") { model.finishOnboarding() }.padding(.top, 22)
            Button("Return to Migration") { withAnimation { step = 3 } }.buttonStyle(.plain).foregroundStyle(.tint).font(.system(size: 13)).padding(.top, 12)
        }
    }
}

/// the tab-style tiles: a small window on the interface wallpaper with its
/// tab strip above, on the left or on the right.
private struct TabStylePreview: View {
    let style: WorkspaceTabStyle
    let dark: Bool
    var body: some View {
        ZStack {
            if let image = SettingsArt.image("InterfaceChoice", dark: dark) { Image(nsImage: image).resizable().scaledToFill() }
            else { LinearGradient(colors: [.cyan, .blue], startPoint: .topLeading, endPoint: .bottomTrailing) }
            let surface = dark ? Color(white: 0.16) : Color.white
            let pane = dark ? Color(white: 0.24) : Color(white: 0.93)
            let strip = dark ? Color(white: 0.3) : Color(white: 0.86)
            Group {
                switch style {
                case .above:
                    VStack(spacing: 2) {
                        HStack(spacing: 2) { ForEach(0..<3, id: \.self) { index in RoundedRectangle(cornerRadius: 1).fill(index == 0 ? surface : strip).frame(height: 5) } }
                        HStack(spacing: 2) { RoundedRectangle(cornerRadius: 2).fill(pane); RoundedRectangle(cornerRadius: 2).fill(pane) }
                    }
                case .left, .right:
                    let column = VStack(spacing: 2) { ForEach(0..<4, id: \.self) { index in RoundedRectangle(cornerRadius: 1).fill(index == 0 ? pane : strip).frame(height: 3) }; Spacer(minLength: 0) }.frame(width: 14)
                    let panes = VStack(spacing: 2) { RoundedRectangle(cornerRadius: 2).fill(pane); HStack(spacing: 2) { RoundedRectangle(cornerRadius: 2).fill(pane); RoundedRectangle(cornerRadius: 2).fill(pane) } }
                    HStack(spacing: 2) { if style == .left { column; panes } else { panes; column } }
                }
            }
            .padding(3).frame(width: 46, height: 38)
            .background(surface, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(.black.opacity(0.18), lineWidth: 0.5))
        }
        .accessibilityHidden(true)
    }
}

/// The agent skill tile: four of the agents Fugue drives, on a white rounded tile.
private struct AgentLogoGrid: View {
    var body: some View {
        let ids = ["claude", "antigravity", "cursor", "codex"]
        let colors: [Color] = [Color(red: 0.91, green: 0.41, blue: 0.24), .orange, .blue, .pink]
        VStack(spacing: 3) {
            ForEach(0..<2, id: \.self) { row in
                HStack(spacing: 3) {
                    ForEach(0..<2, id: \.self) { column in
                        let index = row * 2 + column
                        Group {
                            if let definition = ProgramIconCatalog.glyphs.first(where: { $0.id == ids[index] }), let glyph = ProgramIconCatalog.glyph(definition) {
                                Image(nsImage: glyph).renderingMode(.template).resizable().scaledToFit()
                            } else { Circle() }
                        }.foregroundStyle(colors[index]).frame(width: 14, height: 14)
                    }
                }
            }
        }
        .frame(width: 42, height: 42)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.black.opacity(0.1), lineWidth: 0.5))
        .accessibilityLabel("OnboardingSkill")
    }
}

extension WorkspaceModel {
    /// Ends the onboarding session, as the Start Using / Skip for now do.
    func finishOnboarding() {
        onboardingTabID = nil
        closeSession(controlID)
    }
    /// Starts the chosen agent in a new tab of this session with the migration prompt.
    func startMigration(agent: String, prompt: String) {
        let home = FugueStateDirectory.effectiveHomeDirectoryURL().path
        _ = newTab(cwd: home, command: TerminalLaunchCommand(arguments: ["/usr/bin/env", agent, prompt]), label: "Migrate with " + agent.capitalized, focus: false)
    }
}
