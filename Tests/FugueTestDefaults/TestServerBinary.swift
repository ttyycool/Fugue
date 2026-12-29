import Darwin
import Foundation

/// The `fugue-server` the tests run: a copy of this checkout's build staged outside the
/// repository (`IsolatedTestServer.stage`), never the build itself.
///
/// The checkout may sit in a folder macOS guards (`~/Documents`). A server started from there
/// that answers for itself (`FugueServerSpawner` disclaims responsibility, as the apps start it),
/// or a program it starts that does, asks the user for that folder: the build's own path, its
/// `LC_RPATH` into the checkout, the working directory it inherits. The staged copy lives under
/// `/tmp`, links nothing in the checkout and runs the same code. `TestServerBinaryGuardTests`
/// fails on tests that name the build again.
public enum TestServerBinary {
    public enum Build: String, Sendable, CaseIterable {
        case debug, release
    }

    /// This checkout: the folder `Package.swift` is in.
    public static let repositoryRoot: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .standardizedFileURL

    /// The staged copy of `build`: staged on first use in this process, then the same file. A
    /// build that is not there (or fails to stage) gives a path where nothing is, so the
    /// callers' "is it built" checks skip as before.
    public static func url(_ build: Build = .debug) -> URL {
        lock.lock()
        defer { lock.unlock() }
        if let staged = cache[build] { return staged }
        let destination = directory.appendingPathComponent(build.rawValue).appendingPathComponent("bin/fugue-server")
        var result = directory.appendingPathComponent("\(build.rawValue)-not-built/fugue-server")
        let source = repositoryRoot.appendingPathComponent("server/target/\(build.rawValue)/fugue-server")
        if FileManager.default.isExecutableFile(atPath: source.path) {
            do {
                result = try IsolatedTestServer.stage(from: source, to: destination, within: directory)
            } catch {
                FileHandle.standardError.write(Data("TestServerBinary: could not stage \(source.path): \(error)\n".utf8))
                result = directory.appendingPathComponent("\(build.rawValue)-not-staged/fugue-server")
            }
        }
        precondition(!isInsideRepository(result.path), "a test server must run from outside the checkout: \(result.path)")
        cache[build] = result
        return result
    }

    /// The first staged build of `builds` that exists.
    public static func firstBuilt(_ builds: [Build] = [.debug, .release]) -> URL? {
        builds.map { url($0) }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// Stages `build` of this checkout at `destination` (an app bundle's `Contents/MacOS/...`,
    /// say), for a test that needs the server under a layout of its own. Nil when not built.
    public static func stage(_ build: Build = .debug, to destination: URL, within scratchRoot: URL) throws -> URL? {
        let source = repositoryRoot.appendingPathComponent("server/target/\(build.rawValue)/fugue-server")
        guard FileManager.default.isExecutableFile(atPath: source.path) else { return nil }
        precondition(!isInsideRepository(destination.path), "stage the test server outside the checkout: \(destination.path)")
        return try IsolatedTestServer.stage(from: source, to: destination, within: scratchRoot)
    }

    /// Whether `path` is in this checkout (also through symlinks): what a test must never run.
    public static func isInsideRepository(_ path: String) -> Bool {
        let root = resolved(repositoryRoot.path)
        let target = resolved(path)
        return target == root || target.hasPrefix(root + "/")
    }

    // MARK: -

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [Build: URL] = [:]

    /// `/tmp/fugue-test-server/<pid>`: this process's copies, deleted at exit; those of processes
    /// that are gone (a crashed run) are deleted on the way.
    private static let directory: URL = {
        let parent = URL(fileURLWithPath: "/tmp/fugue-test-server", isDirectory: true)
        let fileManager = FileManager.default
        try? fileManager.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for entry in (try? fileManager.contentsOfDirectory(atPath: parent.path)) ?? [] {
            guard let pid = pid_t(entry), pid != getpid(), kill(pid, 0) != 0, errno == ESRCH else { continue }
            try? fileManager.removeItem(at: parent.appendingPathComponent(entry))
        }
        let own = parent.appendingPathComponent(String(getpid()), isDirectory: true)
        try? fileManager.removeItem(at: own)
        try? fileManager.createDirectory(at: own, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        atexit { try? FileManager.default.removeItem(atPath: "/tmp/fugue-test-server/\(getpid())") }
        return own
    }()

    private static func resolved(_ path: String) -> String {
        // The deepest part that exists, resolved, with the rest appended.
        var existing = URL(fileURLWithPath: path).standardizedFileURL
        var rest: [String] = []
        while !FileManager.default.fileExists(atPath: existing.path), existing.path != "/" {
            rest.insert(existing.lastPathComponent, at: 0)
            existing.deleteLastPathComponent()
        }
        var base = existing.resolvingSymlinksInPath().path
        for part in rest { base += (base.hasSuffix("/") ? "" : "/") + part }
        return base
    }
}
