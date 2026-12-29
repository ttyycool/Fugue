import AppKit
import FugueServerSettingsKit

// "Fugue Server.app": the menu bar icon of this Mac's fugue-server, the Mac counterpart of the
// Windows tray (`server/crates/fugue-server/src/win_ui.rs`). It lives in
// `Fugue.app/Contents/Helpers`, runs once per install, and is started by whichever app starts the
// server (the Terminal app, Fugue Agents) and, when the user turns it on, at login.
//
// Arguments: `--state-dir DIR --socket PATH` (the server the app that started it uses),
// `--show-settings` (open the Server Settings window at once) and `--request-permission KIND
// [--open-settings]` (ask macOS for a permission for this bundle's identity, the server's: macOS
// shows the server, a background process, no prompt; fugue-server starts a copy so).

// The macOS server loads this entry on its main thread. Only the standalone
// launcher and a request forwarded by Launch Services run without a backend.
@_cdecl("fugue_server_menu_run")
public func runFugueServerMenu(_ integrated: Int32) {
    let arguments = HelperArguments(CommandLine.arguments)

    // One per install: a second copy hands its request to the first and quits.
    if integrated == 0, let identifier = Bundle.main.bundleIdentifier,
       NSRunningApplication.runningApplications(withBundleIdentifier: identifier).contains(where: { $0 != NSRunningApplication.current }) {
        if arguments.showSettings {
            DistributedNotificationCenter.default().postNotificationName(
                FugueServerHelper.showSettingsNotification, object: identifier, userInfo: nil, deliverImmediately: true)
        }
        if let request = arguments.permissionRequest {
            DistributedNotificationCenter.default().postNotificationName(
                FugueServerHelper.requestPermissionNotification, object: identifier, userInfo: request.userInfo,
                deliverImmediately: true)
        }
        exit(0)
    }

    SystemTextLanguage.adopt(from: UserDefaults(suiteName: "local.fugue.terminal"))
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        let delegate = HelperAppDelegate(arguments: arguments, integrated: integrated != 0)
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}
