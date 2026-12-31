import AppKit
import Darwin
import Foundation
import FugueServerSettingsKit

/// This Mac's `fugue-server`: Fugue Agents starts it when it is not running, as the Fugue
/// terminal does, so whichever app opens first brings it up. One install carries all three:
/// Deck lives in `Fugue.app/Contents/Applications/Fugue Agents.app` and the server in
/// `Fugue.app/Contents/Helpers/Fugue Server.app/Contents/MacOS/Fugue Server`.
///
/// The server is started detached (it outlives the app that started it) with the arguments the
/// terminal uses, so either app may find it already running. Its lock on the state directory
/// stops a second copy when both start at once.
public enum DeckLocalServer {
    /// The Fugue.app this Deck is embedded in, if any.
    public static func containingFugueApp(of bundleURL: URL = Bundle.main.bundleURL) -> URL? {
        let parent = bundleURL.deletingLastPathComponent()
        guard parent.lastPathComponent == "Applications",
              parent.deletingLastPathComponent().lastPathComponent == "Contents" else { return nil }
        let app = parent.deletingLastPathComponent().deletingLastPathComponent()
        return app.pathExtension == "app" ? app : nil
    }

    /// Opens the Fugue terminal: the one Deck is embedded in, else the installed one.
    public static func openFugueTerminal() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        if let app = containingFugueApp() {
            NSWorkspace.shared.openApplication(at: app, configuration: configuration)
        } else if let installed = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "local.fugue.terminal") {
            NSWorkspace.shared.openApplication(at: installed, configuration: configuration)
        }
    }

    /// Validates that `cwd` is an existing absolute directory to start a terminal of this Mac in: the home folder when it is gone.
    public static func validatedLocalDirectory(_ rawCwd: String?) -> String? {
        guard let rawCwd else { return nil }
        let trimmed = rawCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let expanded = (trimmed as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { return nil }
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue {
            return expanded
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if FileManager.default.fileExists(atPath: home, isDirectory: &isDir), isDir.boolValue {
            return home
        }
        return nil
    }

    /// Where to find `fugue-server`: the Fugue.app around Deck first, then development builds.
    static func binaryCandidates(bundleURL: URL = Bundle.main.bundleURL,
                                 environment: [String: String] = ProcessInfo.processInfo.environment) -> [String] {
        var paths: [String] = []
        if let env = environment["FUGUE_SERVER_BIN"], !env.isEmpty { paths.append(env) }
        // In each Fugue.app: the server inside the helper's bundle first (its own privacy
        // identity, "Fugue Server"), then `Contents/Helpers/fugue-server` (older installs).
        func inApp(_ app: URL) -> [String] { FugueInstall.serverRelativePaths.map { app.appendingPathComponent($0).path } }
        if let app = containingFugueApp(of: bundleURL) {
            paths += inApp(app)
        }
        paths += inApp(bundleURL)
        paths += inApp(bundleURL.deletingLastPathComponent().appendingPathComponent("Fugue.app"))
        paths += inApp(URL(fileURLWithPath: "/Applications/Fugue.app"))
        // In the repository's root, or in the package (apps/macos).
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        for root in [cwd, cwd.deletingLastPathComponent().deletingLastPathComponent()] {
            paths.append(root.appendingPathComponent("server/target/release/fugue-server").path)
            paths.append(root.appendingPathComponent("server/target/debug/fugue-server").path)
        }
        paths.append("/usr/local/bin/fugue-server")
        paths.append("/opt/homebrew/bin/fugue-server")
        return paths
    }

    static func binary() -> String? {
        binaryCandidates().first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// The terminal's shell integration (prompt marks, working directory), from the Fugue.app
    /// around Deck: the server sets it up in the shells it starts.
    static func shellIntegrationDirectory(bundleURL: URL = Bundle.main.bundleURL) -> String? {
        guard let app = containingFugueApp(of: bundleURL) else { return nil }
        let dir = app.appendingPathComponent("Contents/Resources/Fugue_Fugue.bundle/ShellIntegration").path
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: dir, isDirectory: &isDirectory) && isDirectory.boolValue ? dir : nil
    }

    /// Whether something accepts connections on the server's socket (a socket file left by a
    /// server that quit does not count).
    public static func isRunning(socketPath: String = DeckServerClient.defaultLocalSocketPath()) -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return false }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        return result == 0
    }

    /// Starts `fugue-server` unless it already runs, and waits up to `timeout` for its socket.
    /// Blocks: call off the main actor. True when the server answers.
    @discardableResult
    public static func ensureRunning(timeout: TimeInterval = 4) -> Bool {
        let socketPath = DeckServerClient.defaultLocalSocketPath()
        if isRunning(socketPath: socketPath) { return true }
        guard let binary = binary() else { return false }
        let stateDir = DeckServerClient.defaultLocalStateDir()
        try? FileManager.default.createDirectory(atPath: stateDir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        var arguments = ["--state-dir", stateDir,
                         "--socket", stateDir + "/server.sock",
                         "--control-socket", stateDir + "/control.sock"]
        if let shellIntegration = shellIntegrationDirectory() {
            arguments += ["--shell-integration-dir", shellIntegration]
        }
        spawnDetached(binary, arguments: arguments, log: stateDir + "/server.log")
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            // The socket Deck looks for, or the one the new server opens (they differ when
            // FUGUE_SERVER_SOCKET names another).
            if isRunning(socketPath: socketPath) || isRunning(socketPath: stateDir + "/server.sock") {
                ensureMenuBarHelper()
                return true
            }
            usleep(100_000)
        }
        return false
    }

    private static let helperOnce = NSLock()
    nonisolated(unsafe) private static var helperStarted = false

    /// Starts the "Fugue Server" menu bar helper of the Fugue.app around Deck for this Mac's
    /// server, once per launch (a running helper stays as it is). Outside an app bundle (tests,
    /// `swift run`) there is none.
    public static func ensureMenuBarHelper() {
        let first = helperOnce.withLock { () -> Bool in
            defer { helperStarted = true }
            return !helperStarted
        }
        guard first else { return }
        FugueServerHelper.ensureRunning(server: localServer)
    }

    /// This Mac's server as Deck finds it, for the helper and the settings.
    public static var localServer: LocalFugueServer {
        LocalFugueServer(stateDirectory: DeckServerClient.defaultLocalStateDir(), socketPath: DeckServerClient.defaultLocalSocketPath())
    }

    /// Detached, as when the terminal starts it: it keeps running after Deck quits, and is its
    /// own responsible process, so its terminals' privacy permissions are "Fugue Server"'s, not
    /// Deck's (`FugueServerSpawner`).
    static func spawnDetached(_ executable: String, arguments: [String], log: String) {
        _ = try? FugueServerSpawner.spawn(executable: executable, arguments: arguments, logPath: log)
    }
}
