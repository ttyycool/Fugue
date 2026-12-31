import SwiftUI

struct NotificationSettingsView: View {
    /// Redraws when the interface language changes (`L()` reads it outside SwiftUI).
    @Environment(\.locale) private var interfaceLocale
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var navigation: SettingsNavigation
    @Environment(\.colorScheme) private var scheme

    @ViewBuilder private func stateIcon(_ state: ProgramActivityState) -> some View {
        if let image = SettingsArt.image(state.asset, dark: scheme == .dark) {
            Image(nsImage: image).resizable().frame(width: 28, height: 28)
        } else {
            Image(systemName: state.symbol).foregroundStyle(.white).frame(width: 28, height: 28).background(state.color, in: Circle())
        }
    }

    private func toggle(_ title: String, _ key: WritableKeyPath<NotificationPreferences, Bool>, _ id: String, authorize: Bool = false) -> some View {
        SettingsToggleRow(
            title: title,
            isOn: Binding(
                get: { model.notifications[keyPath: key] },
                set: {
                    model.notifications[keyPath: key] = $0
                    if $0 && authorize { model.onRequestNotificationAuthorization?() }
                }
            ),
            identifier: id
        )
    }

    var body: some View {
        if let state = navigation.route.activity { activityPolicy(state) } else { root }
    }

    private var root: some View {
        VStack(alignment: .leading, spacing: 30) {
            SettingsCardSection(title: "In-App Notifications") {
                SettingsCard {
                    SettingsCardRow(vertical: 9) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Notification position")
                                Text(L(format: "Displayed %@", L(model.notifications.position.label).lowercased())).settingsDetail()
                            }
                            Spacer()
                            NotificationPositionPicker(selection: Binding(get: { model.notifications.position }, set: { model.notifications.position = $0 }))
                        }
                    }
                }
            }.id("notification-position")

            SettingsCardSection(title: "Program Activity", subtitle: "How status from processes and agents is handled") {
                SettingsCard {
                    toggle("Show activity in tabs", \.showActivityInTabs, "fugue-activity-tabs")
                    SettingsCardRule()
                    toggle("Show system notifications", \.showSystemNotifications, "fugue-activity-notifications", authorize: true)
                    SettingsCardRule()
                    toggle("Badge Dock icon", \.badgeDockIcon, "fugue-activity-dock-badge")
                    SettingsCardRule()
                    toggle("Play sounds", \.playSounds, "fugue-activity-sounds")
                }
                SettingsCard {
                    ForEach(ProgramActivityState.allCases) { state in
                        Button { navigation.selectActivity(state) } label: {
                            HStack(spacing: 10) {
                                stateIcon(state)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(L(state.label))
                                    Text(model.notifications[state].summary).settingsDetail()
                                }
                                Spacer()
                                Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(.tertiary)
                            }.padding(.horizontal, 10).padding(.vertical, 6).contentShape(Rectangle())
                        }.buttonStyle(.plain).help(L(format: "Opens %@ settings", L(state.label))).accessibilityIdentifier("fugue-activity-policy-" + state.id)
                        if state != ProgramActivityState.allCases.last { SettingsCardRule() }
                    }
                }
                SettingsCard {
                    toggle("Include idle processes in activity", \.includeIdleProcesses, "fugue-activity-idle")
                    SettingsCardRule()
                    toggle("Show each process in tabs", \.showProcessesInActivity, "fugue-activity-processes")
                }
            }.id("program-activity")

            SettingsCardSection(title: "System Notifications") {
                SettingsCard {
                    SettingsToggleRow(
                        title: "Terminal notifications",
                        subtitle: "Programs can send notifications with OSC 9 or OSC 777",
                        subtitleSpacing: 2,
                        isOn: Binding(
                            get: { model.notifications.terminalNotifications },
                            set: {
                                model.notifications.terminalNotifications = $0
                                if $0 { model.onRequestNotificationAuthorization?() }
                            }
                        ),
                        identifier: "fugue-terminal-notifications",
                        vertical: 6
                    )
                }
                permission
            }.id("terminal-notifications")
        }
    }

    @ViewBuilder private var permission: some View {
        switch model.notificationAuthorization {
        case .unknown: Text("Notification permission is unavailable in this launch.").settingsFootnote().padding(.horizontal, 10)
        case .notDetermined: Button("Allow Notifications…") { model.onRequestNotificationAuthorization?() }.accessibilityIdentifier("fugue-notification-permission")
        case .denied: Button("Open Notifications Settings…") { model.onOpenNotificationSettings?() }.accessibilityIdentifier("fugue-notification-permission")
        case .authorized: Text("Notifications are allowed by macOS.").settingsFootnote().padding(.horizontal, 10)
        }
    }

    private func activityPolicy(_ state: ProgramActivityState) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingsCard {
                SettingsCardRow(vertical: 6.5) {
                    HStack(spacing: 10) {
                        stateIcon(state)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Enable status")
                            Text(L(state.detail)).settingsDetail()
                        }
                        Spacer()
                        Toggle("Enable status", isOn: policyBinding(state, \.enabled))
                            .labelsHidden().toggleStyle(SettingsSwitchToggleStyle()).controlSize(.mini)
                            .accessibilityIdentifier("fugue-activity-policy-" + state.id + "-enabled")
                    }
                }
            }
            if model.notifications[state].enabled {
                SettingsCard {
                    policyToggle("Show activity in tabs", state, \.tabs, "tabs")
                    SettingsCardRule()
                    policyToggle("Show system notifications", state, \.notifications, "notifications")
                    SettingsCardRule()
                    policyToggle("Badge Dock icon", state, \.dockBadge, "dock-badge")
                }
                SettingsCard {
                    policyToggle("Play sound", state, \.sound, "sound")
                    if model.notifications[state].sound {
                        SettingsCardRule()
                        SettingsCardRow(vertical: 11) {
                            HStack {
                                Text("Sound")
                                Spacer()
                                Picker("Sound", selection: Binding(
                                    get: { model.notifications.selectedSound(state) },
                                    set: { var value = model.notifications; value[state].soundChoice = $0; model.notifications = value }
                                )) {
                                    ForEach(ProgramActivitySound.allCases) { sound in Text(L(sound.label)).tag(sound) }
                                }.labelsHidden().fixedSize().accessibilityIdentifier("fugue-activity-policy-" + state.id + "-sound-choice")
                                Button { model.playActivitySound(model.notifications.selectedSound(state)) } label: { Image(systemName: "play.fill") }
                                    .buttonStyle(.plain).help("Play").accessibilityLabel("Play")
                                    .accessibilityIdentifier("fugue-activity-policy-" + state.id + "-play")
                            }
                        }
                    }
                }
            }
        }
    }

    private func policyBinding(_ state: ProgramActivityState, _ key: WritableKeyPath<ProgramActivityPolicy, Bool>) -> Binding<Bool> {
        Binding(
            get: { model.notifications[state][keyPath: key] },
            set: { var value = model.notifications; value[state][keyPath: key] = $0; model.notifications = value }
        )
    }

    private func policyToggle(_ title: String, _ state: ProgramActivityState, _ key: WritableKeyPath<ProgramActivityPolicy, Bool>, _ suffix: String) -> some View {
        SettingsToggleRow(title: title, isOn: policyBinding(state, key), identifier: "fugue-activity-policy-" + state.id + "-" + suffix)
    }
}

private struct NotificationPositionPicker: View {
    @Binding var selection: NotificationPosition
    /// A small window preview: three slots along the top edge, three along the bottom.
    var body: some View {
        VStack(spacing: 0) {
            ForEach(0..<2, id: \.self) { row in
                if row == 1 { Spacer(minLength: 0) }
                HStack(spacing: 4) {
                    ForEach(Array(NotificationPosition.allCases.dropFirst(row * 3).prefix(3))) { position in
                        Button { selection = position } label: {
                            Capsule().fill(selection == position ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.black.opacity(0.04))).frame(width: 28, height: 14)
                                .overlay { if selection == position { Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.white) } }
                                .frame(width: 33, height: 20).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).help(sentence(position.label)).accessibilityLabel(sentence(position.label))
                        .accessibilityValue(selection == position ? "Selected" : "Not selected")
                        .accessibilityIdentifier("fugue-notification-position-" + position.id)
                    }
                }
            }
        }.padding(.horizontal, 4).padding(.vertical, 3).frame(width: 112, height: 64)
            // Build 1853: white at half strength over the card, a 1 pt rule, slots darkened 4 %.
            .background(Color.white.opacity(0.5), in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(.primary.opacity(0.035), lineWidth: 1))
            .accessibilityElement(children: .contain).accessibilityLabel("Notification position")
    }
}

private func sentence(_ text: String) -> String { text.prefix(1).uppercased() + text.dropFirst().lowercased() }
