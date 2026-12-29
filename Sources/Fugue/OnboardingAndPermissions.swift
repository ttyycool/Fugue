import AppKit
import SwiftUI
import FugueControlProtocol
import FugueServerSettingsKit

/// Open Onboarding Session… (Build 1758 `client.onboarding`): starts a session in
/// which a coding agent migrates key bindings and appearance from another
/// terminal's configuration into Fugue's init.lua.
enum OnboardingSession {
    struct Source { let name: String; let paths: [String] }
    static let candidates: [Source] = [
        Source(name: "Ghostty", paths: ["~/.config/ghostty/config", "~/Library/Application Support/com.mitchellh.ghostty/config"]),
        Source(name: "iTerm2", paths: ["~/Library/Preferences/com.googlecode.iterm2.plist"]),
        Source(name: "kitty", paths: ["~/.config/kitty/kitty.conf"]),
        Source(name: "Alacritty", paths: ["~/.config/alacritty/alacritty.toml", "~/.config/alacritty/alacritty.yml"]),
        Source(name: "WezTerm", paths: ["~/.wezterm.lua", "~/.config/wezterm/wezterm.lua"]),
        Source(name: "tmux", paths: ["~/.tmux.conf", "~/.config/tmux/tmux.conf"]),
        Source(name: "Zellij", paths: ["~/.config/zellij/config.kdl"])
    ]
    static func detected(home: URL = FugueStateDirectory.effectiveHomeDirectoryURL()) -> [(name: String, path: String)] {
        candidates.compactMap { source in
            source.paths.lazy.map { $0.replacingOccurrences(of: "~", with: home.path) }
                .first { FileManager.default.fileExists(atPath: $0) }.map { (source.name, $0) }
        }
    }
    static func prompt(sources: [(name: String, path: String)], config: URL) -> String {
        var lines = ["Migrate my terminal setup to Fugue, the terminal this session runs in.", "",
                     "## Read these files, and nothing else in my home directory"]
        lines += sources.map { "- \($0.name): \($0.path)" }
        lines += ["", "## Write here", config.path,
                  FileManager.default.fileExists(atPath: config.path)
                    ? "The file exists. Copy it to init.lua.bak-<date> beside it first, keep every existing line, and add one commented section per source."
                    : "The file does not exist yet. Create it, and its directory if needed.",
                  "", "## Fugue in brief",
                  "- `fugue.bind(key, action[, args])` binds a key: `fugue.bind(\"cmd+d\", \"pane.split\", { direction = \"right\" })`.",
                  "- `fugue.unbind(key[, action])` removes a binding, a Fugue default included.",
                  "- Keys are modifiers and one key joined with `+`, unshifted as a US key cap reads, for example `shift+cmd+d`.",
                  "- `fugue actions` lists every action and its arguments; `fugue do client.config.reload` reloads the file.",
                  "- Themes from Ghostty or iTerm files are imported with View › Import Theme File, not in init.lua.",
                  "", "## Report",
                  "When done, reload the configuration and list what you migrated, what you skipped, and any Fugue defaults you replaced."]
        return lines.joined(separator: "\n")
    }
    static func open(delegate: AppDelegate) {
        let home = FugueStateDirectory.effectiveHomeDirectoryURL().path
        let front = NSApp.orderedWindows.lazy.compactMap { ($0 as? WorkspaceWindow)?.model }.first { !$0.isClosed }
        guard let base = front else { delegate.createWorkspaceWindow(directory: home); return }
        let session = base.createSession(name: "Onboarding", cwd: home, startShell: true)
        guard let tab = session.tabs.first else { return }
        let name = NSFullUserName().isEmpty ? NSUserName() : NSFullUserName()
        _ = try? session.setTabLabel(tab.id, label: "Welcome, " + name)
        session.onboardingTabID = tab.id
    }
}

/// Grant System Permissions… (Build 1758 `client.permissions`): privacy settings
/// that programs running in terminals commonly need.
final class SystemPermissionsWindow: NSWindow {
    private static let presenter = SingletonUtilityWindowController<SystemPermissionsWindow, SystemPermissionsView>()

    static func show() {
        // The workspace window carries the chosen color scheme (nil follows the system).
        let appearance = NSApp.windows.first { $0 is WorkspaceWindow && $0.isVisible }?.appearance
        presenter.present(
            makeVisible: true,
            activate: true,
            updateExisting: { window, _ in
                window.appearance = appearance
            },
            makeWindow: {
                SystemPermissionsWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 560, height: 460),
                    styleMask: [.titled, .closable],
                    backing: .buffered,
                    defer: false
                )
            },
            configure: { window in
                window.title = "Grant System Permissions"
                window.appearance = appearance
                window.center()
            },
            content: { _ in SystemPermissionsView() }
        )
    }
}

/// The permissions as this Mac's fugue-server reports them, with its buttons to request each one
/// (the kit's "System Permissions", as in Server Settings). Programs in Fugue terminals run under
/// the server, which is their responsible process, so the server, not this app, is asked (which
/// app System Settings lists it as depends on the permission: `ServerPermissionsDTO.entry`).
/// Without a server that reports them, the panes to open by hand.
private struct SystemPermissionsView: View {
    @StateObject private var store: ServerSettingsStore

    init() {
        ServerSettingsLocalization.language = ServerSettingsLanguage.resolve(fugueDefaults: .standard)
        let socket = FugueServerRuntime.shared?.socketPath
        let directory = FugueServerRuntime.activeStateDirectory?.path ?? LocalFugueServer.standard().stateDirectory
        let server = LocalFugueServer(stateDirectory: directory, socketPath: socket)
        _store = StateObject(wrappedValue: ServerSettingsStore(localServer: server, options: .init(loadsEverythingOnStart: false)))
    }

    var body: some View {
        ServerPermissionsPanel(store: store)
            .frame(width: 560)
            .frame(minHeight: 420)
            .task { await store.start() }
            .onDisappear { store.stop() }
    }
}
