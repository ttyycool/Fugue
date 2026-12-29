import Darwin
import Dispatch
import Foundation

/// Implements `fugue __internal statusline` inside the lightweight `FugueCLI` executable.
///
/// Reads raw JSON from stdin (Claude Code or Antigravity `statusLine.command`) and deduplicates and
/// atomically persists a local per-pane snapshot under `<stateDir>/statusline/<paneUUID>/latest.json`
/// (zero network calls). The v2 shell wrapper runs the user's own `statusLine` command directly on
/// the primary path and only side-taps stdin here; `--chain-b64`, `--chain`, and
/// `FUGUE_STATUSLINE_CHAIN` forwarding remain supported for backwards compatibility with legacy v1
/// wrappers and standalone CLI callers.
public enum AgentStatuslineCommand: Sendable {
    public static let chainEnvKey = "FUGUE_STATUSLINE_CHAIN"
    public static let maxStdinBytes = 512 * 1024
    public static let defaultStdinTimeoutMs: Int32 = 2_000
    public static let defaultChainTimeoutSeconds: TimeInterval = 10.0
    public static let chainKillGraceSeconds: TimeInterval = 1.0

    public struct Options: Equatable, Sendable {
        public var agentHint: String?
        public var chainCommand: String?
        public var directoryOverride: URL?

        public init(
            agentHint: String? = nil,
            chainCommand: String? = nil,
            directoryOverride: URL? = nil
        ) {
            self.agentHint = agentHint
            self.chainCommand = chainCommand
            self.directoryOverride = directoryOverride
        }
    }

    public static func parseOptions(
        _ arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Options {
        var agentHint: String?
        var chainFromB64: String?
        var chainRaw: String?
        var directoryOverride: URL?

        var index = 0
        while index < arguments.count {
            let token = arguments[index]
            if token == "--agent", index + 1 < arguments.count {
                agentHint = arguments[index + 1]
                index += 2
            } else if token.hasPrefix("--agent=") {
                agentHint = String(token.dropFirst("--agent=".count))
                index += 1
            } else if token == "--chain-b64", index + 1 < arguments.count {
                if let decoded = decodeBase64UTF8(arguments[index + 1]), !decoded.isEmpty {
                    chainFromB64 = decoded
                }
                index += 2
            } else if token.hasPrefix("--chain-b64=") {
                let raw = String(token.dropFirst("--chain-b64=".count))
                if let decoded = decodeBase64UTF8(raw), !decoded.isEmpty {
                    chainFromB64 = decoded
                }
                index += 1
            } else if token == "--chain", index + 1 < arguments.count {
                let raw = arguments[index + 1]
                if !raw.isEmpty { chainRaw = raw }
                index += 2
            } else if token.hasPrefix("--chain=") {
                let raw = String(token.dropFirst("--chain=".count))
                if !raw.isEmpty { chainRaw = raw }
                index += 1
            } else if token == "--dir", index + 1 < arguments.count {
                let raw = arguments[index + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                if !raw.isEmpty {
                    directoryOverride = URL(fileURLWithPath: raw, isDirectory: true)
                }
                index += 2
            } else if token.hasPrefix("--dir=") {
                let raw = String(token.dropFirst("--dir=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !raw.isEmpty {
                    directoryOverride = URL(fileURLWithPath: raw, isDirectory: true)
                }
                index += 1
            } else {
                index += 1
            }
        }

        let envChain = environment[chainEnvKey]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedChain = chainFromB64
            ?? chainRaw
            ?? (envChain?.isEmpty == false ? envChain : nil)

        return Options(
            agentHint: agentHint,
            chainCommand: resolvedChain,
            directoryOverride: directoryOverride
        )
    }

    public static func run(
        arguments: [String],
        stateDir: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        stdinData: Data? = nil,
        nowMs: Int64? = nil,
        chainTimeoutSeconds: TimeInterval = defaultChainTimeoutSeconds
    ) -> Int32 {
        let options = parseOptions(arguments, environment: environment)
        let rawStdin = stdinData ?? readBoundedStdinIfPiped(
            maxBytes: maxStdinBytes,
            totalTimeoutMs: defaultStdinTimeoutMs
        )

        if let rawPane = environment[ControlProtocolConstants.paneEnvKey],
           let paneKey = AgentStatuslineStore.normalizedPaneKey(rawPane) {
            let timestamp = nowMs ?? Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
            if let snapshot = AgentStatuslineSnapshot.parse(
                data: rawStdin,
                agentHint: options.agentHint,
                nowMs: timestamp
            ) {
                let baseDir = options.directoryOverride
                    ?? AgentStatuslineStore.defaultDirectory(stateDir: stateDir, environment: environment)
                _ = try? AgentStatuslineStore.writeIfChanged(
                    snapshot,
                    paneKey: paneKey,
                    baseDirectory: baseDir
                )
                _ = try? AgentStatuslineStore.writeAccountIfChanged(
                    snapshot,
                    baseDirectory: baseDir
                )
            }
        }

        guard let chain = options.chainCommand,
              !chain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return 0
        }

        return forwardToChainedCommand(
            chain,
            stdinData: rawStdin,
            environment: environment,
            timeoutSeconds: chainTimeoutSeconds
        )
    }

    /// Reads piped stdin bytes up to `maxBytes` within an overall wall-clock budget `totalTimeoutMs`.
    /// Returns immediately when stdin is a TTY or EOF is reached.
    static func readBoundedStdinIfPiped(
        maxBytes: Int = maxStdinBytes,
        totalTimeoutMs: Int32 = defaultStdinTimeoutMs
    ) -> Data {
        guard isatty(STDIN_FILENO) == 0 else { return Data() }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        let deadline = Date().addingTimeInterval(Double(max(1, totalTimeoutMs)) / 1000.0)

        while true {
            let remainingMs = Int32(max(0, (deadline.timeIntervalSinceNow * 1000.0).rounded(.up)))
            if remainingMs <= 0 { break }
            var pfd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&pfd, 1, remainingMs)
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            if ready == 0 {
                break
            }
            let count = Darwin.read(STDIN_FILENO, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                break
            }
            if count == 0 {
                break
            }
            if result.count < maxBytes {
                let appendCount = min(count, maxBytes - result.count)
                result.append(contentsOf: buffer[..<appendCount])
            } else {
                // Drain remaining bytes would risk stalling; stop once bounded cap is reached.
                break
            }
        }
        return result
    }

    /// Runs `/bin/sh -c <command>` in its own process group (`POSIX_SPAWN_SETPGROUP`), piping `stdinData`
    /// verbatim and inheriting stdout/stderr. Enforces a process-group watchdog (`SIGTERM` -> grace -> `SIGKILL`).
    /// Returns the child's normal exit status, or `0` on spawn failure / signal / timeout so the host CLI never stalls.
    public static func forwardToChainedCommand(
        _ command: String,
        stdinData: Data,
        environment: [String: String],
        timeoutSeconds: TimeInterval = defaultChainTimeoutSeconds,
        killGraceSeconds: TimeInterval = chainKillGraceSeconds
    ) -> Int32 {
        _ = Darwin.signal(SIGPIPE, SIG_IGN)

        var pipeFDs: [Int32] = [-1, -1]
        guard Darwin.pipe(&pipeFDs) == 0 else { return 0 }
        let readFD = pipeFDs[0]
        let writeFD = pipeFDs[1]
        _ = fcntl(readFD, F_SETFD, FD_CLOEXEC)
        _ = fcntl(writeFD, F_SETFD, FD_CLOEXEC)

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_adddup2(&fileActions, readFD, STDIN_FILENO)
        posix_spawn_file_actions_addclose(&fileActions, readFD)
        posix_spawn_file_actions_addclose(&fileActions, writeFD)

        var spawnAttr: posix_spawnattr_t?
        posix_spawnattr_init(&spawnAttr)
        defer { posix_spawnattr_destroy(&spawnAttr) }
        posix_spawnattr_setflags(&spawnAttr, Int16(POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&spawnAttr, 0)

        let argvStrings = ["/bin/sh", "-c", command]
        var cArgs: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) }
        cArgs.append(nil)
        defer {
            for ptr in cArgs where ptr != nil { free(ptr) }
        }

        // Remove FUGUE_STATUSLINE_CHAIN from forwarded child env to avoid accidental recursion.
        var childEnv = environment
        childEnv.removeValue(forKey: chainEnvKey)
        var cEnv: [UnsafeMutablePointer<CChar>?] = childEnv.map { strdup("\($0.key)=\($0.value)") }
        cEnv.append(nil)
        defer {
            for ptr in cEnv where ptr != nil { free(ptr) }
        }

        var pid: pid_t = 0
        let spawnResult = posix_spawn(&pid, "/bin/sh", &fileActions, &spawnAttr, &cArgs, &cEnv)
        _ = Darwin.close(readFD)

        guard spawnResult == 0, pid > 0 else {
            _ = Darwin.close(writeFD)
            return 0
        }

        // Feed raw stdin asynchronously so large payloads never deadlock if the child ignores stdin.
        let writerDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            defer {
                _ = Darwin.close(writeFD)
                writerDone.signal()
            }
            guard !stdinData.isEmpty else { return }
            stdinData.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return }
                var offset = 0
                let total = rawBuffer.count
                while offset < total {
                    let written = Darwin.write(writeFD, base.advanced(by: offset), total - offset)
                    if written < 0 {
                        if errno == EINTR { continue }
                        return
                    }
                    if written == 0 { return }
                    offset += written
                }
            }
        }

        let deadline = Date().addingTimeInterval(max(0.05, timeoutSeconds))
        var status: Int32 = 0
        var exited = false

        while true {
            let result = Darwin.waitpid(pid, &status, WNOHANG)
            if result == pid {
                exited = true
                break
            }
            if result < 0 {
                if errno == EINTR { continue }
                break
            }
            if Date() >= deadline {
                break
            }
            usleep(10_000)
        }

        if !exited {
            _ = Darwin.kill(-pid, SIGTERM)
            let graceDeadline = Date().addingTimeInterval(max(0.05, killGraceSeconds))
            while Date() < graceDeadline {
                let result = Darwin.waitpid(pid, &status, WNOHANG)
                if result == pid || (result < 0 && errno != EINTR) {
                    exited = true
                    break
                }
                usleep(10_000)
            }
            if !exited {
                _ = Darwin.kill(-pid, SIGKILL)
                while Darwin.waitpid(pid, &status, 0) < 0 && errno == EINTR {}
            }
            _ = writerDone.wait(timeout: .now() + .milliseconds(250))
            return 0
        }

        _ = writerDone.wait(timeout: .now() + .milliseconds(250))

        // Match WIFEXITED(status) -> WEXITSTATUS(status), else 0 (killed by signal).
        let termSig = status & 0x7F
        if termSig == 0 {
            return (status >> 8) & 0xFF
        }
        return 0
    }

    public static func encodeBase64UTF8(_ text: String) -> String {
        Data(text.utf8).base64EncodedString()
    }

    public static func decodeBase64UTF8(_ encoded: String) -> String? {
        guard let data = Data(base64Encoded: encoded) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
