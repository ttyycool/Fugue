import Darwin
import Foundation
import FugueControlProtocol
import os

/// Outcome of evaluating a scheduled task's Bash precondition script.
enum FeishuSchedulePreconditionResult: Equatable, Sendable {
    /// Exit code 0 and trimmed stdout == `"1"`.
    case pass
    /// Exit code 0 and trimmed stdout != `"1"`; `detail` holds the first stdout line (<= 200 chars).
    case skip(detail: String)
    /// Non-zero exit, signal termination, timeout, output limit exceeded, missing cwd, or spawn error.
    case failed(detail: String)
}

/// Runs scheduled-task Bash preconditions off the main thread in an isolated process group,
/// enforcing a hard wall-clock timeout and combined stdout+stderr byte cap.
enum FeishuSchedulePreconditionRunner {
    static let defaultTimeout: TimeInterval = 30.0
    static let defaultMaxOutputBytes: Int = 64 * 1024
    static let maxSkipDetailCharacters: Int = 200

    private static let bashPath = "/bin/bash"
    private static let requiredUserPathEntries: [String] = [
        "/opt/homebrew/bin",
        "/usr/local/bin"
    ]
    private static let requiredSystemPathEntries: [String] = [
        "/usr/bin",
        "/bin",
        "/usr/sbin",
        "/sbin"
    ]

    private struct CancelState: Sendable {
        var cancelled = false
        var childPID: pid_t = 0
    }

    /// Expands `~` against `homeDirectory` and trims surrounding whitespace.
    static func expandWorkingDirectory(
        _ raw: String,
        homeDirectory: String = FugueStateDirectory.effectiveHomeDirectoryURL().path
    ) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed == "~" { return homeDirectory }
        if trimmed.hasPrefix("~/") {
            return homeDirectory + String(trimmed.dropFirst(1))
        }
        return (trimmed as NSString).expandingTildeInPath
    }

    /// Augments `existingPath` so it always includes `~/.local/bin`, `/opt/homebrew/bin`,
    /// `/usr/local/bin`, `/usr/bin`, `/bin`, `/usr/sbin`, and `/sbin` without duplicates,
    /// keeping caller-supplied custom entries ahead of system directories.
    static func augmentedPath(
        existingPath: String?,
        homeDirectory: String = FugueStateDirectory.effectiveHomeDirectoryURL().path
    ) -> String {
        let localBin = homeDirectory + "/.local/bin"
        let userEntries = [localBin] + requiredUserPathEntries
        let systemSet = Set(requiredSystemPathEntries)

        var existing: [String] = []
        var seen = Set<String>()
        if let existingPath, !existingPath.isEmpty {
            for part in existingPath.split(separator: ":") {
                let entry = String(part)
                guard !entry.isEmpty, seen.insert(entry).inserted else { continue }
                existing.append(entry)
            }
        }

        let missingUserEntries = userEntries.filter { !seen.contains($0) }
        var combined: [String] = []
        var insertedUserExtras = false
        for entry in existing {
            if !insertedUserExtras && systemSet.contains(entry) {
                for extra in missingUserEntries where seen.insert(extra).inserted {
                    combined.append(extra)
                }
                insertedUserExtras = true
            }
            combined.append(entry)
        }
        if !insertedUserExtras {
            for extra in missingUserEntries where seen.insert(extra).inserted {
                combined.append(extra)
            }
        }
        for sys in requiredSystemPathEntries where seen.insert(sys).inserted {
            combined.append(sys)
        }
        return combined.joined(separator: ":")
    }

    /// Builds the environment dictionary passed to `/bin/bash -c <script>`.
    static func buildEnvironment(
        base: [String: String] = ProcessInfo.processInfo.environment,
        taskID: String,
        taskName: String,
        fireAt: Date,
        triggerKind: FeishuScheduleRunRecord.TriggerKind,
        timeZoneID: String? = nil,
        homeDirectory: String = FugueStateDirectory.effectiveHomeDirectoryURL().path
    ) -> [String: String] {
        var env = base
        env["PATH"] = augmentedPath(existingPath: base["PATH"], homeDirectory: homeDirectory)
        let iso = ISO8601DateFormatter()
        env["FUGUE_SCHEDULE_TASK_ID"] = taskID
        env["FUGUE_SCHEDULE_TASK_NAME"] = taskName
        env["FUGUE_SCHEDULE_FIRE_AT"] = iso.string(from: fireAt)
        env["FUGUE_SCHEDULE_TRIGGER"] = triggerKind.rawValue
        let effectiveTZ: String
        if let rawTZ = timeZoneID?.trimmingCharacters(in: .whitespacesAndNewlines), !rawTZ.isEmpty {
            effectiveTZ = FugueScheduleTimeZone.validatedIdentifier(rawTZ) ?? rawTZ
        } else {
            effectiveTZ = TimeZone.current.identifier
        }
        env["TZ"] = effectiveTZ
        env["FUGUE_SCHEDULE_TIME_ZONE"] = effectiveTZ
        return env
    }

    /// Extracts the first non-empty line of `stdout` (clamped to `maxCharacters`) for skip details.
    static func skipDetail(
        from stdout: String,
        maxCharacters: Int = maxSkipDetailCharacters
    ) -> String {
        let normalized = stdout
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let firstLine = normalized
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? ""
        guard !firstLine.isEmpty else {
            return L("Precondition returned empty output.")
        }
        let limit = max(1, maxCharacters)
        guard firstLine.count > limit else {
            return firstLine
        }
        if limit == 1 {
            return String(firstLine.prefix(1))
        }
        return String(firstLine.prefix(limit - 1)) + "…"
    }

    /// Executes `/bin/bash -c <script>` asynchronously on a dedicated background thread.
    static func run(
        script: String,
        workingDirectory: String,
        taskID: String,
        taskName: String,
        fireAt: Date,
        triggerKind: FeishuScheduleRunRecord.TriggerKind,
        timeZoneID: String? = nil,
        timeout: TimeInterval = defaultTimeout,
        maxOutputBytes: Int = defaultMaxOutputBytes,
        baseEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: String = FugueStateDirectory.effectiveHomeDirectoryURL().path
    ) async -> FeishuSchedulePreconditionResult {
        let resolvedCWD = expandWorkingDirectory(workingDirectory, homeDirectory: homeDirectory)
        var isDir: ObjCBool = false
        guard !resolvedCWD.isEmpty,
              FileManager.default.fileExists(atPath: resolvedCWD, isDirectory: &isDir),
              isDir.boolValue else {
            return .failed(
                detail: L(format: "Precondition working directory does not exist: %@", workingDirectory)
            )
        }

        let effectiveTimeout = max(0.05, timeout)
        let effectiveMaxOutput = max(1, maxOutputBytes)
        let environment = buildEnvironment(
            base: baseEnvironment,
            taskID: taskID,
            taskName: taskName,
            fireAt: fireAt,
            triggerKind: triggerKind,
            timeZoneID: timeZoneID,
            homeDirectory: homeDirectory
        )
        let cancelState = OSAllocatedUnfairLock(initialState: CancelState())

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let thread = Thread {
                    let result = Self.runSyncInProcessGroup(
                        script: script,
                        workingDirectory: resolvedCWD,
                        environment: environment,
                        timeout: effectiveTimeout,
                        maxOutputBytes: effectiveMaxOutput,
                        cancelState: cancelState
                    )
                    continuation.resume(returning: result)
                }
                thread.name = "fugue.schedule.precondition"
                thread.qualityOfService = .utility
                thread.start()
            }
        } onCancel: {
            let pidToKill: pid_t = cancelState.withLock { state in
                state.cancelled = true
                return state.childPID
            }
            if pidToKill > 0 {
                Self.terminateProcessGroup(pidToKill)
            }
        }
    }

    // MARK: - POSIX Process Group Runner

    private static func runSyncInProcessGroup(
        script: String,
        workingDirectory: String,
        environment: [String: String],
        timeout: TimeInterval,
        maxOutputBytes: Int,
        cancelState: OSAllocatedUnfairLock<CancelState>
    ) -> FeishuSchedulePreconditionResult {
        if cancelState.withLock({ $0.cancelled }) {
            return .failed(detail: L("Precondition execution was cancelled."))
        }

        var outFDs: [Int32] = [-1, -1]
        guard Darwin.pipe(&outFDs) == 0 else {
            return .failed(
                detail: L(format: "Precondition failed to start /bin/bash: %@", String(cString: strerror(errno)))
            )
        }
        var errFDs: [Int32] = [-1, -1]
        guard Darwin.pipe(&errFDs) == 0 else {
            let err = errno
            Darwin.close(outFDs[0])
            Darwin.close(outFDs[1])
            return .failed(
                detail: L(format: "Precondition failed to start /bin/bash: %@", String(cString: strerror(err)))
            )
        }

        var outRead = outFDs[0]
        var outWrite = outFDs[1]
        var errRead = errFDs[0]
        var errWrite = errFDs[1]

        defer {
            if outRead >= 0 { Darwin.close(outRead) }
            if outWrite >= 0 { Darwin.close(outWrite) }
            if errRead >= 0 { Darwin.close(errRead) }
            if errWrite >= 0 { Darwin.close(errWrite) }
        }

        for fd in [outRead, outWrite, errRead, errWrite] {
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        }

        var actions: posix_spawn_file_actions_t? = nil
        let actionsInit = posix_spawn_file_actions_init(&actions)
        guard actionsInit == 0 else {
            return .failed(
                detail: L(format: "Precondition failed to start /bin/bash: %@", String(cString: strerror(actionsInit)))
            )
        }
        defer { posix_spawn_file_actions_destroy(&actions) }

        var attributes: posix_spawnattr_t? = nil
        let attrInit = posix_spawnattr_init(&attributes)
        guard attrInit == 0 else {
            return .failed(
                detail: L(format: "Precondition failed to start /bin/bash: %@", String(cString: strerror(attrInit)))
            )
        }
        defer { posix_spawnattr_destroy(&attributes) }

        _ = posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        _ = posix_spawn_file_actions_adddup2(&actions, outWrite, STDOUT_FILENO)
        _ = posix_spawn_file_actions_adddup2(&actions, errWrite, STDERR_FILENO)
        _ = posix_spawn_file_actions_addchdir_np(&actions, workingDirectory)

        var defaultSigs = sigset_t()
        var emptySigs = sigset_t()
        sigemptyset(&defaultSigs)
        sigemptyset(&emptySigs)
        for sig in [SIGPIPE, SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGCHLD, SIGTSTP, SIGTTIN, SIGTTOU] {
            sigaddset(&defaultSigs, sig)
        }
        _ = posix_spawnattr_setsigdefault(&attributes, &defaultSigs)
        _ = posix_spawnattr_setsigmask(&attributes, &emptySigs)
        _ = posix_spawnattr_setpgroup(&attributes, 0)
        _ = posix_spawnattr_setflags(
            &attributes,
            Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT)
        )

        let argv: [UnsafeMutablePointer<CChar>?] = [
            strdup(bashPath),
            strdup("-c"),
            strdup(script),
            nil
        ]
        let envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }

        var childPID: pid_t = 0
        let spawnStatus = posix_spawn(&childPID, bashPath, &actions, &attributes, argv, envp)
        // Close parent copies of write ends immediately so parent receives EOF when child closes them.
        Darwin.close(outWrite); outWrite = -1
        Darwin.close(errWrite); errWrite = -1

        guard spawnStatus == 0, childPID > 0 else {
            return .failed(
                detail: L(format: "Precondition failed to start /bin/bash: %@", String(cString: strerror(spawnStatus)))
            )
        }

        let spawnedPID = childPID
        let cancelledBeforeRegister = cancelState.withLock { state -> Bool in
            state.childPID = spawnedPID
            return state.cancelled
        }
        defer {
            cancelState.withLock { $0.childPID = 0 }
        }

        if cancelledBeforeRegister {
            terminateProcessGroup(childPID)
            var ignored: Int32 = 0
            _ = reapChild(childPID, status: &ignored)
            return .failed(detail: L("Precondition execution was cancelled."))
        }

        setNonBlocking(outRead)
        setNonBlocking(errRead)

        var stdoutData = Data()
        var totalOutputBytes = 0
        var exceededOutputLimit = false
        var timedOut = false
        var cancelled = false
        var exited = false
        var exitStatus: Int32 = 0
        var exitObservedAt: TimeInterval? = nil
        var killedAfterExit = false
        var readBuffer = [UInt8](repeating: 0, count: 16_384)

        let deadline = ProcessInfo.processInfo.systemUptime + timeout

        func drainPipe(_ fd: inout Int32, captureStdout: Bool) {
            while fd >= 0 {
                let n = Darwin.read(fd, &readBuffer, readBuffer.count)
                if n > 0 {
                    if captureStdout {
                        let remaining = max(0, maxOutputBytes - stdoutData.count)
                        if remaining > 0 {
                            stdoutData.append(contentsOf: readBuffer[0..<min(n, remaining)])
                        }
                    }
                    totalOutputBytes += n
                    if totalOutputBytes > maxOutputBytes {
                        exceededOutputLimit = true
                        return
                    }
                } else if n == 0 {
                    Darwin.close(fd)
                    fd = -1
                    return
                } else {
                    if errno == EINTR { continue }
                    if errno == EAGAIN || errno == EWOULDBLOCK { return }
                    Darwin.close(fd)
                    fd = -1
                    return
                }
            }
        }

        while outRead >= 0 || errRead >= 0 || !exited {
            let now = ProcessInfo.processInfo.systemUptime

            if cancelState.withLock({ $0.cancelled }) {
                cancelled = true
                terminateProcessGroup(childPID)
                break
            }

            if !exited && now >= deadline {
                timedOut = true
                terminateProcessGroup(childPID)
                break
            }

            var pollFDs: [pollfd] = []
            if outRead >= 0 {
                pollFDs.append(pollfd(fd: outRead, events: Int16(POLLIN), revents: 0))
            }
            if errRead >= 0 {
                pollFDs.append(pollfd(fd: errRead, events: Int16(POLLIN), revents: 0))
            }

            if !pollFDs.isEmpty {
                let pollTimeoutMs: Int32
                if exited {
                    pollTimeoutMs = 10
                } else {
                    let remainingMs = Int32(ceil(max(0.001, deadline - now) * 1000.0))
                    pollTimeoutMs = min(25, max(1, remainingMs))
                }
                let ready = poll(&pollFDs, nfds_t(pollFDs.count), pollTimeoutMs)
                if ready > 0 {
                    for pfd in pollFDs where pfd.revents != 0 {
                        if pfd.fd == outRead {
                            drainPipe(&outRead, captureStdout: true)
                        } else if pfd.fd == errRead {
                            drainPipe(&errRead, captureStdout: false)
                        }
                        if exceededOutputLimit { break }
                    }
                }
            } else {
                let sleepInterval = min(0.01, max(0.001, deadline - now))
                Thread.sleep(forTimeInterval: sleepInterval)
            }

            if exceededOutputLimit {
                terminateProcessGroup(childPID)
                break
            }

            if !exited {
                let waited = waitpid(childPID, &exitStatus, WNOHANG)
                if waited == childPID || (waited < 0 && errno != EINTR) {
                    exited = true
                    exitObservedAt = ProcessInfo.processInfo.systemUptime
                }
            }

            // If Bash exited while a background child in the same process group still holds
            // stdout/stderr open, reap the remaining process group so pipes reach EOF promptly.
            if exited && (outRead >= 0 || errRead >= 0), let exitedAt = exitObservedAt {
                let sinceExit = ProcessInfo.processInfo.systemUptime - exitedAt
                if !killedAfterExit && sinceExit >= 0.05 {
                    terminateProcessGroup(childPID)
                    killedAfterExit = true
                }
                if sinceExit >= 0.25 {
                    if outRead >= 0 { Darwin.close(outRead); outRead = -1 }
                    if errRead >= 0 { Darwin.close(errRead); errRead = -1 }
                }
            }
        }

        if outRead >= 0 { Darwin.close(outRead); outRead = -1 }
        if errRead >= 0 { Darwin.close(errRead); errRead = -1 }

        if !exited {
            _ = reapChild(childPID, status: &exitStatus)
        }

        if cancelled {
            return .failed(detail: L("Precondition execution was cancelled."))
        }
        if exceededOutputLimit {
            return .failed(detail: formatOutputLimitFailure(maxOutputBytes: maxOutputBytes))
        }
        if timedOut {
            return .failed(detail: L(format: "Precondition timed out after %@s.", formatTimeout(timeout)))
        }

        let termSignal = exitStatus & 0x7f
        if termSignal != 0 {
            return .failed(detail: L(format: "Precondition terminated by signal %d.", Int(termSignal)))
        }

        let exitCode = Int((exitStatus >> 8) & 0xff)
        if exitCode != 0 {
            return .failed(detail: L(format: "Precondition exited with status %d.", exitCode))
        }

        let stdoutString = String(decoding: stdoutData, as: UTF8.self)
        if stdoutString.trimmingCharacters(in: .whitespacesAndNewlines) == "1" {
            return .pass
        }
        return .skip(detail: skipDetail(from: stdoutString))
    }

    private static func setNonBlocking(_ fd: Int32) {
        guard fd >= 0 else { return }
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }

    private static func terminateProcessGroup(_ pid: pid_t) {
        guard pid > 0 else { return }
        if Darwin.kill(-pid, SIGKILL) != 0 && errno != ESRCH {
            _ = Darwin.kill(pid, SIGKILL)
        }
    }

    private static func reapChild(_ pid: pid_t, status: inout Int32) -> Bool {
        guard pid > 0 else { return true }
        for _ in 0..<50 {
            let r = waitpid(pid, &status, WNOHANG)
            if r == pid { return true }
            if r < 0 && errno != EINTR { return true }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return false
    }

    private static func formatTimeout(_ seconds: TimeInterval) -> String {
        if seconds.rounded() == seconds {
            return String(Int(seconds))
        }
        return String(format: "%.2g", seconds)
    }

    private static func formatOutputLimitFailure(maxOutputBytes: Int) -> String {
        if maxOutputBytes >= 1024 && maxOutputBytes % 1024 == 0 {
            return L(format: "Precondition exceeded the %d KiB output limit.", maxOutputBytes / 1024)
        }
        return L(format: "Precondition exceeded the %d-byte output limit.", maxOutputBytes)
    }
}
