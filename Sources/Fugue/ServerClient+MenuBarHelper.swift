import Foundation
import FugueServerSettingsKit

extension FugueServerClient {
    /// Starts the "Fugue Server" menu bar helper (`Fugue.app/Contents/Helpers/Fugue Server.app`)
    /// for this server: its status icon, start/stop/restart and Server Settings window. A running
    /// helper stays as it is; builds without the helper (`swift run`, tests) have none.
    func ensureMenuBarHelper() {
        // The full regression's debug instances run their own scratch servers: no menu bar
        // helper for them (it would stay behind each run, in the menu bar).
        guard ProcessInfo.processInfo.environment["FUGUE_NO_MENU_BAR_HELPER"] != "1" else { return }
        let server = LocalFugueServer(stateDirectory: stateDirectory.path, socketPath: socketPath)
        DispatchQueue.main.async { FugueServerHelper.ensureRunning(server: server) }
    }
}
