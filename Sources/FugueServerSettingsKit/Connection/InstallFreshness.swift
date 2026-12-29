import Foundation

// One install (`Fugue.app`) carries three programs that update as one bundle but keep running
// separately: the Terminal app, Fugue Agents, the "Fugue Server" menu bar helper, and fugue-server
// itself. An update replaces the bundle on disk; every process that was running keeps the code it
// started with. Each of them finds out here whether it, or the server it talks to, is still what
// the install on disk carries, so each can catch up on its own: an app by reopening itself (its
// terminals live in the server, so nothing ends), the server by restarting (which ends its
// terminals, so that is asked for or waits for a quiet moment).

/// What a build of fugue-server says it is (`server.info`: `build`, `revision`, `executable`, with
/// the feature `build_identity.v1`), or what the install on disk says its server is.
public struct ServerBuildIdentity: Equatable, Sendable {
    /// The app's build number (`CFBundleVersion`): for display, and to say which is newer.
    public var build: String?
    /// What the server binary is (`FugueServerRevision`, written by `scripts/build.sh`). Two
    /// builds with the same revision carry the same server: no restart needed between them.
    public var revision: String?
    /// Where the server runs from, or would be started from.
    public var executable: String?

    public init(build: String? = nil, revision: String? = nil, executable: String? = nil) {
        self.build = build
        self.revision = revision
        self.executable = executable
    }
}

/// How the running server relates to the install an app belongs to.
public enum ServerFreshness: Equatable, Sendable {
    /// The running server is the one the install carries.
    case current
    /// The install carries another server than the one running from it: an update replaced the
    /// bundle, and the server has to restart to become it.
    case stale(running: ServerBuildIdentity, installed: ServerBuildIdentity)
    /// The running server belongs to another install (a QA or debug build sharing the runtime
    /// directory, or a copy elsewhere on disk). Nothing here replaces it.
    case foreign(executable: String)
    /// Nothing to compare: not an install (`swift run`, tests), or a server that says nothing.
    case unknown

    public var isStale: Bool {
        if case .stale = self { return true }
        return false
    }

    /// - Parameters:
    ///   - running: what `server.info` reports.
    ///   - reportsIdentity: whether the server has `build_identity.v1`. A server from before it
    ///     says nothing about itself; any install that carries a revision is newer than it.
    ///   - installed: the server of the install on disk; nil outside an install.
    public static func evaluate(running: ServerBuildIdentity, reportsIdentity: Bool,
                                installed: ServerBuildIdentity?) -> ServerFreshness {
        guard let installed, let installedRevision = installed.revision, !installedRevision.isEmpty else { return .unknown }
        guard reportsIdentity else { return .stale(running: running, installed: installed) }
        guard let runningPath = running.executable, !runningPath.isEmpty else { return .unknown }
        if let installedPath = installed.executable, !samePath(runningPath, installedPath) {
            return .foreign(executable: runningPath)
        }
        return running.revision == installedRevision ? .current : .stale(running: running, installed: installed)
    }

    static func samePath(_ lhs: String, _ rhs: String) -> Bool {
        func resolved(_ path: String) -> String {
            FugueServerSpawner.realPath(path) ?? URL(fileURLWithPath: path).standardizedFileURL.path
        }
        return resolved(lhs) == resolved(rhs)
    }
}

extension ServerInfoDTO {
    public static let buildIdentityFeature = "build_identity.v1"

    public var reportsBuildIdentity: Bool { features?.contains(Self.buildIdentityFeature) == true }
    public var buildIdentity: ServerBuildIdentity { ServerBuildIdentity(build: build, revision: revision, executable: executable) }

    /// How this running server relates to the install at `app`.
    public func freshness(against app: URL?) -> ServerFreshness {
        ServerFreshness.evaluate(running: buildIdentity, reportsIdentity: reportsBuildIdentity,
                                 installed: app.flatMap(FugueInstall.installedServer(in:)))
    }
}

extension FugueInstall {
    /// The build number an app bundle on disk carries now. `Bundle` keeps the `Info.plist` it read
    /// when the process started, so this reads the file itself. Nil while the bundle is missing
    /// or half written (an update is replacing it): ask again later.
    public static func buildOnDisk(of bundleURL: URL) -> String? {
        infoOnDisk(of: bundleURL)?["CFBundleVersion"] as? String
    }

    static func infoOnDisk(of bundleURL: URL) -> [String: Any]? {
        let plist = bundleURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        return info
    }

    /// The server the install at `app` carries now: its build number and revision from the
    /// helper bundle's `Info.plist` on disk, and where its binary is. Nil without a server.
    public static func installedServer(in app: URL) -> ServerBuildIdentity? {
        guard let binary = serverBinary(in: app) else { return nil }
        let info = infoOnDisk(of: app.appendingPathComponent(helperRelativePath))
        return ServerBuildIdentity(build: info?["CFBundleVersion"] as? String,
                                   revision: info?["FugueServerRevision"] as? String,
                                   executable: FugueServerSpawner.realPath(binary) ?? binary)
    }
}

/// Whether the bundle a process runs from was replaced by another build since it started.
public struct RunningBuild: Equatable, Sendable {
    /// The build this process is (`CFBundleVersion` as the bundle had it at launch).
    public var running: String
    /// The build its bundle carries on disk now.
    public var onDisk: String

    public init(running: String, onDisk: String) {
        self.running = running
        self.onDisk = onDisk
    }

    public var isReplaced: Bool { running != onDisk }

    /// Nil outside an app bundle, and while the bundle on disk cannot be read.
    public static func current(bundle: Bundle = .main) -> RunningBuild? {
        guard bundle.bundleURL.pathExtension == "app",
              let running = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              let onDisk = FugueInstall.buildOnDisk(of: bundle.bundleURL) else { return nil }
        return RunningBuild(running: running, onDisk: onDisk)
    }
}
