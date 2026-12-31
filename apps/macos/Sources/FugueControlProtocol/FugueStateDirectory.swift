import Darwin
import Foundation

/// Resolves `--state-dir`, `FUGUE_STATE_DIR`, effective home directories, and isolated preferences suite names.
public enum FugueStateDirectory: Sendable {
    public static func extractFlag(from arguments: [String]) throws -> (stateDir: String?, remaining: [String]) {
        var remaining: [String] = []
        var found: String?
        var i = 0
        while i < arguments.count {
            let token = arguments[i]
            if token == "--" {
                remaining.append(contentsOf: arguments[i...])
                break
            } else if token == "--state-dir" {
                i += 1
                guard i < arguments.count, !arguments[i].isEmpty else {
                    throw LocalControlFailure("--state-dir requires a directory path", code: .badRequest)
                }
                found = arguments[i]
            } else if token.hasPrefix("--state-dir=") {
                let val = String(token.dropFirst("--state-dir=".count))
                guard !val.isEmpty else {
                    throw LocalControlFailure("--state-dir requires a directory path", code: .badRequest)
                }
                found = val
            } else {
                remaining.append(token)
            }
            i += 1
        }
        return (found, remaining)
    }

    public static func resolve(rawPath: String, create: Bool) throws -> URL {
        guard !rawPath.isEmpty, !rawPath.contains("\0") else {
            throw LocalControlFailure("Invalid --state-dir path", code: .badRequest)
        }
        let homePath = effectiveHomeDirectoryURL().path
        let expanded = rawPath == "~"
            ? homePath
            : rawPath.hasPrefix("~/")
                ? homePath + rawPath.dropFirst()
                : (rawPath as NSString).expandingTildeInPath
        let absolute = expanded.hasPrefix("/")
            ? expanded
            : URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(expanded).path
        if create && !FileManager.default.fileExists(atPath: absolute) {
            try FileManager.default.createDirectory(
                atPath: absolute,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            _ = chmod(absolute, 0o700)
        }
        let resolved = URL(fileURLWithPath: absolute, isDirectory: true).resolvingSymlinksInPath()
        if create {
            _ = chmod(resolved.path, 0o700)
        }
        return resolved
    }

    /// Info.plist key with which a build pins its own state directory. Only `scripts/build.sh --dev`
    /// writes it; bundles without it (production, QA, Debug) resolve their state directory as before.
    public static let pinnedInfoPlistKey = "FugueStateDirectory"

    /// Variables a Fugue terminal exports that name one particular running instance.
    static let instanceEnvironmentKeys = [
        ControlProtocolConstants.socketEnvKey,
        ControlProtocolConstants.paneEnvKey,
        ControlProtocolConstants.sessionEnvKey,
        ControlProtocolConstants.cliEnvKey,
        "FUGUE_TAB",
    ]

    /// The state directory a bundle pins in its Info.plist, if any.
    public static func pinnedRawPath(infoDictionary: [String: Any]?) -> String? {
        guard let raw = (infoDictionary?[pinnedInfoPlistKey] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        return raw
    }

    /// The state directory to use: an explicit `--state-dir`, else the directory pinned by the bundle,
    /// else an inherited `FUGUE_STATE_DIR`. The pin outranks the variable because a running Fugue exports
    /// `FUGUE_STATE_DIR` to its terminals, so the variable describes whichever app the shell belongs to.
    public static func rawPath(flag: String?, pinned: String?, environment: [String: String]) -> String? {
        for candidate in [flag, pinned, environment[ControlProtocolConstants.stateDirEnvKey]] {
            if let candidate, !candidate.isEmpty { return candidate }
        }
        return nil
    }

    /// The state directory requested for an app launch. The private `--debug-socket` harness keeps its own
    /// isolation (throwaway preferences, socket and agent root), so a pinned directory is ignored there.
    public static func launchRawPath(
        arguments: [String],
        environment: [String: String],
        infoDictionary: [String: Any]?
    ) throws -> String? {
        let (flag, _) = try extractFlag(from: Array(arguments.dropFirst()))
        let pinned = arguments.contains("--debug-socket") ? nil : pinnedRawPath(infoDictionary: infoDictionary)
        return rawPath(flag: flag, pinned: pinned, environment: environment)
    }

    /// The environment for a CLI whose bundle pins a state directory (`ownCLI` is that bundle's
    /// `Contents/Resources/bin/fugue`). Every Fugue exports its own bundled CLI as `FUGUE_CLI` to its panes,
    /// so when that variable names this CLI the shell is one of its own app's terminals and the environment is
    /// left as it is: an instance launched with an explicit `--state-dir`, or by the debug harness, keeps
    /// addressing itself. Anywhere else (for example the installed Fugue's pane the command was typed in) the
    /// variables naming the other instance are dropped and the pinned directory is used, so a dev build's
    /// `fugue` never controls a different Fugue.
    public static func environment(
        _ environment: [String: String],
        pinnedTo pinned: String?,
        ownCLI: String?
    ) -> [String: String] {
        guard let pinned, !pinned.isEmpty else { return environment }
        if let inherited = environment[ControlProtocolConstants.cliEnvKey], let ownCLI,
           refersToSameFile(inherited, ownCLI) {
            return environment
        }
        var result = environment
        for key in instanceEnvironmentKeys { result.removeValue(forKey: key) }
        result[ControlProtocolConstants.stateDirEnvKey] = pinned
        return result
    }

    public static func preferencesSuiteName(for stateDir: URL) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in stateDir.path.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return String(format: "local.fugue.state.%016llx", hash)
    }

    public static func effectiveHomeDirectoryURL(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fallback: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        if let raw = environment["HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           raw.hasPrefix("/"), !raw.contains("\0") {
            let trimmed = raw.count > 1 && raw.hasSuffix("/") ? String(raw.dropLast()) : raw
            return URL(fileURLWithPath: trimmed, isDirectory: true)
        }
        return fallback
    }

    /// Whether two paths name one file, through links and whatever the case of their letters.
    private static func refersToSameFile(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == rhs { return true }
        var left = stat()
        var right = stat()
        guard stat(lhs, &left) == 0, stat(rhs, &right) == 0 else { return false }
        return left.st_dev == right.st_dev && left.st_ino == right.st_ino
    }
}
