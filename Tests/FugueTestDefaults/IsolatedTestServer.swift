import Darwin
import Foundation

/// Stages a self-contained copy of `fugue-server` under a temporary directory so a test process
/// that disclaims macOS TCC responsibility never touches the repository or any TCC-protected
/// folder (such as `~/Documents`) through build-time `LC_RPATH` entries, inherited `cwd`, or
/// user shell startup files.
public enum IsolatedTestServer {
    public enum StageError: Error, CustomStringConvertible {
        case toolFailed(tool: String, status: Int32, stderr: String)
        case missingGhosttyLibrary(rpaths: [String])
        case remainingAbsoluteRpaths(binary: String, rpaths: [String])
        case frameworksEscapesScratch(frameworks: String, scratch: String)

        public var description: String {
            switch self {
            case .toolFailed(let tool, let status, let stderr):
                return "\(tool) exited \(status): \(stderr)"
            case .missingGhosttyLibrary(let rpaths):
                return "could not locate libghostty-vt.dylib from LC_RPATH \(rpaths)"
            case .remainingAbsoluteRpaths(let binary, let rpaths):
                return "\(binary) still has non-@ LC_RPATH entries: \(rpaths)"
            case .frameworksEscapesScratch(let frameworks, let scratch):
                return "../Frameworks (\(frameworks)) must stay inside scratch (\(scratch))"
            }
        }
    }

    /// Minimal environment restricted to `directory` (under `/tmp` or temporary scratch) and
    /// system directories.
    public static func environment(directory: URL, extra: [String: String] = [:]) -> [String: String] {
        var env: [String: String] = [
            "HOME": directory.path,
            "PATH": "/usr/bin:/bin",
            "SHELL": "/bin/sh",
            "ZDOTDIR": directory.path,
            "PWD": directory.path,
            "TMPDIR": "/tmp",
            "FUGUE_REMOTES_FILE": "none",
        ]
        for (k, v) in extra { env[k] = v }
        return env
    }

    /// Copies `sourceBinary` to `destination` (at least two path components below `scratchRoot`,
    /// e.g. `scratch/bin/fugue-server` or `.../Contents/MacOS/fugue-server`), copies
    /// `libghostty-vt.dylib` into `../Frameworks/` when linked, deletes every build-time non-`@`
    /// `LC_RPATH`, verifies none remain, and ad-hoc re-signs `destination`.
    @discardableResult
    public static func stage(from sourceBinary: URL, to destination: URL, within scratchRoot: URL) throws -> URL {
        let fm = FileManager.default
        let binDir = destination.deletingLastPathComponent()
        try fm.createDirectory(at: binDir, withIntermediateDirectories: true)
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        try fm.copyItem(at: sourceBinary, to: destination)

        let absRpaths = try nonAtRpaths(of: destination)
        if try linksRpathGhosttyVT(destination) {
            let frameworks = binDir.deletingLastPathComponent().appendingPathComponent("Frameworks", isDirectory: true)
            let normFrameworks = frameworks.standardizedFileURL.path
            let normScratch = scratchRoot.standardizedFileURL.path
            guard normFrameworks == normScratch || normFrameworks.hasPrefix(normScratch + "/") else {
                throw StageError.frameworksEscapesScratch(frameworks: normFrameworks, scratch: normScratch)
            }
            try fm.createDirectory(at: frameworks, withIntermediateDirectories: true)
            let stagedDylib = frameworks.appendingPathComponent("libghostty-vt.dylib")
            if !fm.fileExists(atPath: stagedDylib.path) {
                let sourceDylib = try findGhosttyVTDylib(rpaths: absRpaths, sourceBinary: sourceBinary)
                let realDylib = URL(fileURLWithPath: realPath(sourceDylib.path) ?? sourceDylib.path)
                try fm.copyItem(at: realDylib, to: stagedDylib)
            }
        }

        for rpath in absRpaths {
            _ = try runTool("/usr/bin/install_name_tool", arguments: ["-delete_rpath", rpath, destination.path])
        }

        let remaining = try nonAtRpaths(of: destination)
        guard remaining.isEmpty else {
            throw StageError.remainingAbsoluteRpaths(binary: destination.path, rpaths: remaining)
        }

        _ = try runTool("/usr/bin/codesign", arguments: ["--force", "--sign", "-", destination.path])
        return destination
    }

    private static func linksRpathGhosttyVT(_ binary: URL) throws -> Bool {
        let out = try runTool("/usr/bin/otool", arguments: ["-L", binary.path])
        return out.contains("@rpath/libghostty-vt.dylib")
    }

    private static func nonAtRpaths(of binary: URL) throws -> [String] {
        let out = try runTool("/usr/bin/otool", arguments: ["-l", binary.path])
        var inRpath = false
        var rpaths: [String] = []
        for rawLine in out.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("cmd ") {
                inRpath = line.dropFirst(4).trimmingCharacters(in: .whitespaces) == "LC_RPATH"
                continue
            }
            if inRpath, line.hasPrefix("path ") {
                let rest = String(line.dropFirst(5))
                let path: String
                if let range = rest.range(of: " (offset ", options: .backwards) {
                    path = String(rest[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
                } else {
                    path = rest.trimmingCharacters(in: .whitespaces)
                }
                if !path.isEmpty, !path.hasPrefix("@") {
                    rpaths.append(path)
                }
                inRpath = false
            }
        }
        return rpaths
    }

    private static func findGhosttyVTDylib(rpaths: [String], sourceBinary: URL) throws -> URL {
        let fm = FileManager.default
        // A copy staged before (`TestServerBinary`): its library is in its own `../Frameworks`.
        let beside = sourceBinary.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Frameworks/libghostty-vt.dylib")
        if fm.fileExists(atPath: beside.path) { return beside }
        for dir in rpaths {
            let candidate = URL(fileURLWithPath: dir).appendingPathComponent("libghostty-vt.dylib")
            if fm.fileExists(atPath: candidate.path) { return candidate }
        }
        if let envDir = ProcessInfo.processInfo.environment["FUGUE_GHOSTTY_VT_DIR"], !envDir.isEmpty {
            let candidate = URL(fileURLWithPath: envDir).appendingPathComponent("lib/libghostty-vt.dylib")
            if fm.fileExists(atPath: candidate.path) { return candidate }
        }
        var walk = sourceBinary.deletingLastPathComponent()
        for _ in 0..<8 {
            let candidate = walk.appendingPathComponent(".cache/ghostty-vt/lib/libghostty-vt.dylib")
            if fm.fileExists(atPath: candidate.path) { return candidate }
            walk = walk.deletingLastPathComponent()
        }
        throw StageError.missingGhosttyLibrary(rpaths: rpaths)
    }

    private static func runTool(_ path: String, arguments: [String]) throws -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            throw StageError.toolFailed(
                tool: path,
                status: proc.terminationStatus,
                stderr: String(decoding: errData, as: UTF8.self)
            )
        }
        return String(decoding: outData, as: UTF8.self)
    }

    private static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}

/// Temporarily switches this test process's `cwd` and environment variables to an isolated scratch
/// directory while launching responsibility-disclaimed helper processes that inherit process state
/// (e.g. `LocalFugueServer.start` / `FugueServerClient.connectOrLaunch`), and restores everything
/// in `restore()` / `deinit`.
public final class IsolatedProcessScope {
    private let previousCwd: String
    private var savedEnv: [String: String?] = [:]
    private var restored = false

    private static let clearedKeys = [
        "FUGUE_GHOSTTY_VT_DIR",
        "CODEX_HOME",
        "XDG_CONFIG_HOME",
        "XDG_STATE_HOME",
        "FUGUE_AGENT_HOME",
        "OLDPWD",
    ]

    public init(directory: URL, overrides: [String: String] = [:]) {
        if let server = overrides["FUGUE_SERVER_BIN"] {
            precondition(!TestServerBinary.isInsideRepository(server),
                         "FUGUE_SERVER_BIN names the checkout's build; use a staged copy (TestServerBinary): \(server)")
        }
        precondition(!TestServerBinary.isInsideRepository(directory.path), "the scope's directory must be outside the checkout")
        previousCwd = FileManager.default.currentDirectoryPath
        let target = IsolatedTestServer.environment(directory: directory, extra: overrides)
        for key in Set(Self.clearedKeys).union(target.keys) {
            savedEnv.updateValue(getenv(key).map { String(cString: $0) }, forKey: key)
        }
        for key in Self.clearedKeys where target[key] == nil {
            unsetenv(key)
        }
        for (key, value) in target {
            setenv(key, value, 1)
        }
        FileManager.default.changeCurrentDirectoryPath(directory.path)
    }

    public func restore() {
        guard !restored else { return }
        restored = true
        FileManager.default.changeCurrentDirectoryPath(previousCwd)
        for (key, value) in savedEnv {
            if let value {
                setenv(key, value, 1)
            } else {
                unsetenv(key)
            }
        }
    }

    deinit {
        restore()
    }
}
