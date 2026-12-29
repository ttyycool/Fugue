import AppKit
import Darwin
import Foundation

/// This Mac's fugue-server as the apps around it find, start and stop it: the Terminal app, Fugue
/// Agents and the "Fugue Server" menu bar helper. One install carries all of them:
///
/// - `Fugue.app/Contents/Helpers/Fugue Server.app`: server, menu and settings in
///   the main executable, with the detached terminal and app-server host beside it.
///   The existing `Contents/Helpers/fugue-server` link also starts the main executable.
/// - `Fugue.app/Contents/Applications/Fugue Agents.app`: Fugue Agents (`Fugue Deck.app` before
///   it was renamed).
public struct LocalFugueServer: Equatable, Sendable {
    /// The runtime directory: sockets, pid, log (`/tmp/fugue-<uid>` unless told otherwise).
    public var stateDirectory: String
    public var socketPath: String
    public var controlSocketPath: String

    public init(stateDirectory: String, socketPath: String? = nil, controlSocketPath: String? = nil) {
        self.stateDirectory = stateDirectory
        self.socketPath = socketPath ?? stateDirectory + "/server.sock"
        self.controlSocketPath = controlSocketPath ?? stateDirectory + "/control.sock"
    }

    public static var defaultRuntimeDirectory: String { "/tmp/fugue-\(getuid())" }

    /// The server the apps use unless told otherwise: `FUGUE_STATE_DIR` / `FUGUE_SERVER_SOCKET`,
    /// else the default runtime directory.
    public static func standard(environment: [String: String] = ProcessInfo.processInfo.environment) -> LocalFugueServer {
        let dir = environment["FUGUE_STATE_DIR"].flatMap { $0.isEmpty ? nil : $0 } ?? defaultRuntimeDirectory
        let socket = environment["FUGUE_SERVER_SOCKET"].flatMap { $0.isEmpty ? nil : $0 }
        return LocalFugueServer(stateDirectory: dir, socketPath: socket)
    }

    /// Where the server writes its log when an app starts it (`>> server.log`).
    public var logPath: String { stateDirectory + "/server.log" }

    // MARK: Running

    /// Whether something accepts connections on the server socket (a file left by a server that
    /// quit does not count).
    public func isRunning() -> Bool { Self.accepts(socketPath) }

    static func accepts(_ path: String) -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return false }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        } == 0
    }

    /// The arguments the Terminal app and Deck start the server with. The default runtime
    /// directory is left out, so the server keeps its settings in its persistent directory
    /// (`~/Library/Application Support/Fugue/server`); any other directory holds everything.
    public func launchArguments(shellIntegrationDirectory: String?) -> [String] {
        func normalized(_ path: String) -> String {
            URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath().path
        }
        var arguments: [String] = []
        if normalized(stateDirectory) != normalized(Self.defaultRuntimeDirectory) {
            arguments += ["--state-dir", stateDirectory]
        }
        arguments += ["--socket", socketPath, "--control-socket", controlSocketPath]
        if let shellIntegrationDirectory, !shellIntegrationDirectory.isEmpty {
            arguments += ["--shell-integration-dir", shellIntegrationDirectory]
        }
        return arguments
    }

    /// Starts `binary` detached (it outlives whoever started it) unless the server runs, and
    /// waits up to `timeout` for its socket. Blocks: call off the main thread.
    @discardableResult
    public func start(binary: String, shellIntegrationDirectory: String?, timeout: TimeInterval = 6) -> Bool {
        if isRunning() { return true }
        try? FileManager.default.createDirectory(atPath: stateDirectory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        Self.spawnDetached(binary, arguments: launchArguments(shellIntegrationDirectory: shellIntegrationDirectory), log: logPath)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if isRunning() { return true }
            usleep(100_000)
        }
        return false
    }

    /// Waits up to `timeout` for the socket to stop answering.
    @discardableResult
    public func waitUntilStopped(timeout: TimeInterval = 6) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !isRunning() { return true }
            usleep(100_000)
        }
        return !isRunning()
    }

    /// Detached and its own responsible process (`FugueServerSpawner`): it outlives the app and
    /// its terminals' privacy permissions are "Fugue Server"'s.
    static func spawnDetached(_ executable: String, arguments: [String], log: String) {
        _ = try? FugueServerSpawner.spawn(executable: executable, arguments: arguments, logPath: log)
    }
}

// MARK: - The install

/// Finds the parts of one Fugue install from any of them.
public enum FugueInstall {
    /// The Fugue.app that `bundleURL` is or sits in: Fugue.app itself, Deck
    /// (`Contents/Applications/…`) or a helper (`Contents/Helpers/…`).
    public static func fugueApp(around bundleURL: URL = Bundle.main.bundleURL) -> URL? {
        var url = bundleURL.standardizedFileURL
        for _ in 0..<4 {
            if url.pathExtension == "app",
               serverRelativePaths.contains(where: { FileManager.default.fileExists(atPath: url.appendingPathComponent($0).path) })
                || FileManager.default.fileExists(atPath: url.appendingPathComponent(helperRelativePath).path) {
                return url
            }
            url = url.deletingLastPathComponent()
        }
        return nil
    }

    public static let helperRelativePath = "Contents/Helpers/Fugue Server.app"

    /// Where an install keeps the server, first choice first: inside the helper's bundle (its
    /// own privacy identity, "Fugue Server"), else directly in `Contents/Helpers` (installs from
    /// before; today a link to the first).
    public static let serverRelativePaths = [
        helperRelativePath + "/Contents/MacOS/Fugue Server",
        helperRelativePath + "/Contents/MacOS/fugue-server",
        "Contents/Helpers/fugue-server",
    ]

    public static func serverBinary(in app: URL) -> String? {
        serverRelativePaths.lazy.map { app.appendingPathComponent($0).path }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// The `fugue` CLI the Terminal app gives agents (`Contents/Resources/bin/fugue`): the agent
    /// integrations name it, so every app installs them with the same command.
    public static func cliPath(in app: URL) -> String? {
        let path = app.appendingPathComponent("Contents/Resources/bin/fugue").path
        return FileManager.default.isExecutableFile(atPath: path) ? path : nil
    }

    public static func shellIntegrationDirectory(in app: URL) -> String? {
        let dir = app.appendingPathComponent("Contents/Resources/Fugue_Fugue.bundle/ShellIntegration").path
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: dir, isDirectory: &isDirectory) && isDirectory.boolValue ? dir : nil
    }

    public static func helperApp(in app: URL) -> URL? {
        let helper = app.appendingPathComponent(helperRelativePath)
        return FileManager.default.fileExists(atPath: helper.path) ? helper : nil
    }

    /// Where an install keeps Fugue Agents, first choice first: its name since the rename, then
    /// the name it had before ("Fugue Deck"), so a half-updated install still finds it.
    public static let deckRelativePaths = [
        "Contents/Applications/Fugue Agents.app",
        "Contents/Applications/Fugue Deck.app",
    ]

    public static func deckApp(in app: URL) -> URL? {
        deckRelativePaths.lazy.map { app.appendingPathComponent($0) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }
}

// MARK: - The menu bar helper

/// Starting the "Fugue Server" menu bar helper and asking it for its window.
public enum FugueServerHelper {
    public static let showIconNotification = Notification.Name("fugue.server.showIcon")
    public static let integratedNotification = Notification.Name("fugue.server.integrated")
    /// Posted (distributed) to have a running helper show its Server Settings window. The object
    /// is the helper's bundle identifier, so a dev build's helper does not answer the installed
    /// one's.
    public static let showSettingsNotification = Notification.Name("dev.fugue.server-helper.show-settings")
    public static let showSettingsArgument = "--show-settings"
    /// `--page NAME` with `--show-settings`, and `page` in the notification's user info: the
    /// page the window opens at (`ServerSettingsPage` raw value).
    public static let pageArgument = "--page"

    /// Posted (distributed, object: the helper's bundle identifier) to have a running helper ask
    /// macOS for a permission: user info `kind` (`ServerPermissionKind` raw value) and
    /// `open_settings` ("1" to open the pane afterwards).
    public static let requestPermissionNotification = Notification.Name("dev.fugue.server-helper.request-permission")
    /// `--request-permission KIND [--open-settings]`: the same at launch. fugue-server starts the
    /// helper so (`open -n -g … --args …`); a second copy hands it to the running one.
    public static let requestPermissionArgument = "--request-permission"
    public static let openSettingsArgument = "--open-settings"
    /// Given to the helper when it reopens itself because an update replaced its bundle: it is
    /// the same helper going on, so it does not start a server the user had stopped (as a
    /// helper opened by hand or at login does).
    public static let afterUpdateArgument = "--after-update"

    /// The arguments a helper started with `argv` reopens itself with after an update: the
    /// server it was started for, without what was asked of it once (showing its Settings
    /// window, a permission request), which was done.
    public static func reopenArguments(from argv: [String]) -> [String] {
        var kept: [String] = []
        var index = 1
        while index < argv.count {
            switch argv[index] {
            case "--state-dir", "--socket":
                if index + 1 < argv.count { kept += [argv[index], argv[index + 1]] }
                index += 1
            case pageArgument, requestPermissionArgument:
                index += 1
            default:
                break
            }
            index += 1
        }
        return kept + [afterUpdateArgument]
    }

    /// What a helper is asked to request, from its arguments or the notification's user info.
    public struct PermissionRequest: Equatable, Sendable {
        public var kind: ServerPermissionKind
        public var openSettings: Bool

        public init(kind: ServerPermissionKind, openSettings: Bool) {
            self.kind = kind
            self.openSettings = openSettings
        }

        public init?(arguments argv: [String]) {
            guard let at = argv.firstIndex(of: FugueServerHelper.requestPermissionArgument), at + 1 < argv.count,
                  let kind = ServerPermissionKind(rawValue: argv[at + 1]) else { return nil }
            self.init(kind: kind, openSettings: argv.contains(FugueServerHelper.openSettingsArgument))
        }

        public init?(userInfo: [AnyHashable: Any]?) {
            guard let raw = userInfo?["kind"] as? String, let kind = ServerPermissionKind(rawValue: raw) else { return nil }
            self.init(kind: kind, openSettings: (userInfo?["open_settings"] as? String) == "1")
        }

        public var userInfo: [String: String] { ["kind": kind.rawValue, "open_settings": openSettings ? "1" : "0"] }
        public var arguments: [String] {
            [FugueServerHelper.requestPermissionArgument, kind.rawValue] + (openSettings ? [FugueServerHelper.openSettingsArgument] : [])
        }
    }

    /// Has the helper of the install around `bundleURL` ask macOS for `kind`: a running helper
    /// through the notification, else the helper started with the request. For a server on this
    /// Mac that prompts itself (before `permissions.helper.v1`), whose prompts macOS never shows.
    /// False outside an app bundle (`swift run`, tests).
    @discardableResult
    public static func requestPermission(
        _ request: PermissionRequest,
        around bundleURL: URL = Bundle.main.bundleURL
    ) -> Bool {
        guard NSClassFromString("XCTestCase") == nil,
              let app = FugueInstall.fugueApp(around: bundleURL),
              let helper = FugueInstall.helperApp(in: app),
              let identifier = Bundle(url: helper)?.bundleIdentifier else { return false }
        if !NSRunningApplication.runningApplications(withBundleIdentifier: identifier).isEmpty {
            DistributedNotificationCenter.default().postNotificationName(
                requestPermissionNotification, object: identifier, userInfo: request.userInfo, deliverImmediately: true)
            return true
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        configuration.arguments = request.arguments
        NSWorkspace.shared.openApplication(at: helper, configuration: configuration)
        return true
    }

    /// Starts the helper of the install around `bundleURL` for `server`, unless it already runs
    /// (a running helper just stays). Does nothing outside an app bundle (`swift run`, tests).
    @discardableResult
    public static func ensureRunning(
        server: LocalFugueServer = .standard(),
        around bundleURL: URL = Bundle.main.bundleURL,
        showSettings: Bool = false,
        page: ServerSettingsPage? = nil
    ) -> Bool {
        guard NSClassFromString("XCTestCase") == nil,
              let app = FugueInstall.fugueApp(around: bundleURL),
              let helper = FugueInstall.helperApp(in: app) else { return false }
        let identifier = Bundle(url: helper)?.bundleIdentifier
        let running = identifier.map { !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty } ?? false
        if running {
            if let identifier {
                DistributedNotificationCenter.default().postNotificationName(
                    showIconNotification, object: identifier, userInfo: nil, deliverImmediately: true)
            }
            if showSettings, let identifier {
                DistributedNotificationCenter.default().postNotificationName(
                    showSettingsNotification, object: identifier, userInfo: page.map { ["page": $0.rawValue] },
                    deliverImmediately: true)
            }
            return true
        }
        // The combined server creates its menu as it starts. AppKit registration
        // can trail the socket becoming available by a run-loop turn.
        if !showSettings, Bundle(url: helper)?.object(forInfoDictionaryKey: "FugueIntegratedServer") as? Bool == true,
           server.isRunning() { return true }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = showSettings
        configuration.addsToRecentItems = false
        configuration.arguments = ["--state-dir", server.stateDirectory, "--socket", server.socketPath]
            + (showSettings ? [showSettingsArgument] : [])
            + (showSettings ? page.map { [pageArgument, $0.rawValue] } ?? [] : [])
        NSWorkspace.shared.openApplication(at: helper, configuration: configuration)
        return true
    }
}
