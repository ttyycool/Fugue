import SwiftUI

/// How an app hosts the server settings pages. The default is what Fugue Agents and the menu bar
/// helper show: every row the server keeps a setting for, and nothing of the host app's own.
///
/// The Terminal hosts the same pages with its own configuration: it leaves out the rows it has
/// another place (or no place) for, and fills the slots with what only an app that holds
/// connections to the remote hosts and schedules' title templates can draw. A slot is a closure
/// that returns the host app's view for that spot; an unset slot draws nothing.
///
/// Set it with `.serverSettingsHosting(_:)` around `ServerSettingsPageView` /
/// `ServerSettingsDetail`.
public struct ServerSettingsHosting {
    public init() {}

    // MARK: Rows of the server's own surfaces

    /// Feishu: the card with Default agent, Allow control from Feishu and Owner.
    public var showsFeishuServerRows = true
    /// Remote Hosts: "Allow this host to control this Mac's terminals" in the Add / Edit dialog
    /// and "Can control this Mac" on a host's row. A host keeps the setting it has when the
    /// dialog does not show it.
    public var showsHostPeerControl = true
    /// Remote Hosts: Remove Host asks before it removes.
    public var confirmsHostRemoval = true
    /// Scheduled Tasks: the task editor's and the run history's plain buttons (Cancel, Close) are
    /// the Settings pages' capsules. A sheet does not take its page's button style, so the
    /// sheets set it themselves; the Terminal's own sheets never did, and show the system's.
    public var sheetsUseCapsuleButtons = true
    /// Web Shell › Relay › Configure in Remote Hosts…: the setting Remote Hosts opens at (the
    /// Terminal opens the page at its top).
    public var webShellRemoteHostsTarget: String? = "remote-hosts-relay"

    // MARK: Slots

    /// Integrations › Coding Agents: what follows the section's own cards (the Terminal: Reset
    /// tab name on new session, a setting of its own tabs and not one the server keeps).
    public var codingAgentsAccessory: (() -> AnyView)?
    /// Integrations › Agent Commands: an agent's tile (by its id on the server, `side` points), as
    /// the host app's tabs show it. Unset: the agent's logo on a plain tile.
    public var agentTile: ((_ agent: String, _ side: CGFloat) -> AnyView)?
    /// Integrations › Feishu: what follows the section's own cards (the Terminal: Topic Routing,
    /// the groups its own Feishu bridge opens tabs' topics in).
    public var feishuAccessory: (() -> AnyView)?
    /// Remote Hosts, a configured host's row.
    public var hostRow = HostRow()
    /// Remote Hosts › Machines on the Relay: what follows a machine that is already added, with
    /// the host it was added as (the Terminal: New Session). Machines not added yet show Connect….
    public var addedRelayMachineAccessory: ((RelayNodeDTO, RemoteHostDTO) -> AnyView)?
    /// Remote Hosts: the icon of the Add Remote Host dialog's headline (the Terminal draws its
    /// own globe with a plus badge). Unset: the system's globe.
    public var addHostIcon: (() -> AnyView)?
    /// Remote Hosts: presents the Add / Edit dialog in a window of the host app's own, instead
    /// of as a sheet of the page (the Terminal's dialog is a panel without the Settings window's
    /// tint and styles).
    public var presentHostEditor: ((ServerSettingsHostEditor) -> Void)?
    /// Remote Hosts: saves what the Add / Edit dialog holds through the host app, instead of
    /// `remote_hosts.add` / `remote_hosts.update` (the Terminal connects to a new host before it
    /// saves it, then opens a session there; a host that does not answer is not saved). Returns
    /// why the host was not saved, nil when it was. While the app saves, the dialog shows its
    /// "Connecting…" line; a clearing of the token field removes the saved token.
    public var saveHost: ((ServerSettingsHostSubmission) async -> String?)?
    /// Remote Hosts: removes a host through the host app, instead of `remote_hosts.remove` (the
    /// Terminal closes its connection to the host first).
    public var removeHost: ((RemoteHostDTO) async -> Void)?
    /// Scheduled Tasks › Schedule Defaults: the line under Default Title Template, for the
    /// template and the default time zone as typed (the Terminal: "Preview: …", or why the
    /// template is invalid).
    public var scheduleDefaultTitlePreview: ((_ template: String, _ timeZone: String) -> AnyView)?
    /// The task editor: the line under Title Template (the Terminal: "Next title preview: …").
    public var scheduleTaskTitlePreview: ((ScheduleTitlePreviewRequest) -> AnyView)?

    public struct HostRow {
        public init() {}
        /// Before the name (the Terminal: its connection's status dot).
        public var leading: ((RemoteHostDTO) -> AnyView)?
        /// Under the address (the Terminal: its connection's status line).
        public var status: ((RemoteHostDTO) -> AnyView)?
        /// Before Edit and Remove (the Terminal: New Session and Disconnect, or Reconnect).
        public var actions: ((RemoteHostDTO) -> AnyView)?
        /// In the row's menu, between Edit Host… and Remove Host.
        public var menuItems: ((RemoteHostDTO) -> AnyView)?
    }

    /// The default: Fugue Agents' and the menu bar helper's.
    public static let standard = ServerSettingsHosting()
}

/// What the task editor holds when it asks the host app for the title preview: the fields as
/// typed.
public struct ScheduleTitlePreviewRequest {
    /// The task being edited; nil for a new one.
    public var taskID: String?
    public var name: String
    public var prompt: String
    /// The agent's id (`claude`, `codex`, …).
    public var agent: String
    /// `cron`, `once` or `interval`.
    public var triggerKind: String
    /// The trigger's field: the cron expression, the one-shot time or the interval's minutes.
    public var triggerExpression: String
    /// The cron trigger's time zone field.
    public var timeZone: String
    public var calendarID: String
    /// `workday` or `restday`.
    public var calendarDayType: String
    public var titleTemplate: String
}

/// What the Add / Edit Remote Host dialog holds when its Connect or Save is pressed, as typed.
public struct ServerSettingsHostSubmission: Equatable, Sendable {
    /// The host being edited; nil for a new one.
    public var hostID: String?
    public var name: String
    public var address: String
    public var token: String
}

/// The Add / Edit Remote Host dialog, handed to a host app that presents it itself
/// (`ServerSettingsHosting.presentHostEditor`), or made by one that opens the dialog from its own
/// menus and commands (`add`, `edit`).
@MainActor
public struct ServerSettingsHostEditor {
    let model: HostEditorModel
    let store: ServerSettingsStore
    let hosting: ServerSettingsHosting

    /// Add Remote Host: empty, or filled in with an address (a pairing link, a machine found on
    /// the relay with the `routes` that reach it and whether it asks for a token).
    public static func add(store: ServerSettingsStore, hosting: ServerSettingsHosting, name: String = "", address: String = "",
                           routes: [(title: String, address: String)] = [], authRequired: Bool? = nil) -> ServerSettingsHostEditor {
        ServerSettingsHostEditor(
            model: HostEditorModel(name: name, address: address, choices: routes.map { .init(title: $0.title, address: $0.address) },
                                   authRequired: authRequired),
            store: store, hosting: hosting)
    }

    /// Edit Remote Host for a host the app holds itself.
    public static func edit(store: ServerSettingsStore, hosting: ServerSettingsHosting, id: String, name: String, address: String,
                            token: String?) -> ServerSettingsHostEditor {
        ServerSettingsHostEditor(model: HostEditorModel(editing: id, name: name, address: address, token: token), store: store, hosting: hosting)
    }

    /// The window's title: "Add Remote Host" or "Edit Remote Host".
    public var title: String { SL(model.isEditing ? "Edit Remote Host" : "Add Remote Host") }
    public var isEditing: Bool { model.isEditing }
    /// Add Remote Host with nothing filled in or typed yet.
    public var isBlank: Bool { !model.isEditing && model.name.isEmpty && model.address.isEmpty && model.token.isEmpty }

    /// The dialog; `done` closes the window (Cancel, or the host was saved).
    public func view(done: @escaping () -> Void) -> some View {
        HostEditorSheet(model: model, store: store, done: done)
            .serverSettingsHosting(hosting)
    }
}

private struct ServerSettingsHostingKey: EnvironmentKey {
    // Closures of views: read and called on the main actor only, as every environment value of a view.
    nonisolated(unsafe) static let defaultValue = ServerSettingsHosting.standard
}

extension EnvironmentValues {
    var serverSettingsHosting: ServerSettingsHosting {
        get { self[ServerSettingsHostingKey.self] }
        set { self[ServerSettingsHostingKey.self] = newValue }
    }
}

/// A sheet's plain buttons: the Settings capsules, unless the host app's sheets show the system's.
private struct SheetButtonStyle: ViewModifier {
    @Environment(\.serverSettingsHosting) private var hosting

    func body(content: Content) -> some View {
        if hosting.sheetsUseCapsuleButtons {
            content.buttonStyle(SettingsCapsuleButtonStyle())
        } else {
            content
        }
    }
}

extension View {
    func serverSettingsSheetButtons() -> some View { modifier(SheetButtonStyle()) }

    /// Hosts the server settings pages inside this view as `hosting` says.
    public func serverSettingsHosting(_ hosting: ServerSettingsHosting) -> some View {
        environment(\.serverSettingsHosting, hosting)
    }
}
