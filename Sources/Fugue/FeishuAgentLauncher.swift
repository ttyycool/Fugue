import Foundation
import FugueCodingAgents
import os

/// Starting a coding agent from Feishu: launch command lines and live model catalogs per agent.
enum FeishuLauncherAgent: String, CaseIterable, Codable, Identifiable, Sendable {
    case codex
    case traex
    case claude
    case antigravity
    case cursor

    var id: String { rawValue }

    /// The agent this launcher starts. Raw values are persisted, so they stay as they are.
    var agent: CodingAgent {
        switch self {
        case .codex: return .codex
        case .traex: return .traex
        case .claude: return .claude
        case .antigravity: return .agy
        case .cursor: return .cursor
        }
    }

    init?(agent: CodingAgent) {
        guard let match = Self.allCases.first(where: { $0.agent == agent }) else { return nil }
        self = match
    }

    var displayName: String { agent.label }

    var optionLabel: String { agent.descriptor.launcherOptionLabel }

    var executable: String { agent.integration.executables[0] }

    var relayHarness: AgentRelayHarness { AgentRelayHarness(agent: agent) }

    static func suggestedPartner(
        forSourceAgentName sourceAgentName: String,
        preferred: FeishuLauncherAgent
    ) -> (agent: FeishuLauncherAgent, role: AgentRelayRolePreset) {
        let detectedSource = CodingAgent.detect(text: sourceAgentName).flatMap(FeishuLauncherAgent.init(agent:))

        let chosenAgent: FeishuLauncherAgent
        if let detectedSource, detectedSource == preferred {
            chosenAgent = (detectedSource == .claude) ? .codex : .claude
        } else {
            chosenAgent = preferred
        }

        let defaultRole: AgentRelayRolePreset = (detectedSource == .claude) ? .implementPlan : .reviewAndTest
        return (chosenAgent, defaultRole)
    }

    static func shellQuoted(_ text: String) -> String {
        CodingAgent.shellQuoted(text)
    }

    /// Leaves bare ASCII identifiers (`gpt-6.1-sol`, `vendor/gpt-6-luna`) unquoted while single-quoting
    /// values containing shell glob metacharacters such as `[1m]` (`'claude-opus-5-5[1m]'`).
    static func shellQuotedIfNeeded(_ token: String) -> String {
        CodingAgent.shellQuotedIfNeeded(token)
    }

    func buildLaunchCommandLine(
        model: String? = nil,
        effort: String? = nil,
        fastMode: Bool = false,
        initialPrompt: String? = nil,
        promptFilePath: String? = nil
    ) -> String {
        agent.buildLaunchCommandLine(
            model: model,
            effort: effort,
            fastMode: fastMode,
            initialPrompt: initialPrompt,
            promptFilePath: promptFilePath
        )
    }
}

struct FeishuLauncherOption: Equatable, Sendable {
    var value: String
    var label: String
}

struct AgentModelOption: Equatable, Codable, Sendable {
    var id: String
    var label: String
    var efforts: [String]
    var isDefault: Bool
    var supportsFastMode: Bool

    init(
        id: String,
        label: String,
        efforts: [String] = [],
        isDefault: Bool = false,
        supportsFastMode: Bool = false
    ) {
        self.id = id
        self.label = label
        self.efforts = efforts
        self.isDefault = isDefault
        self.supportsFastMode = supportsFastMode
    }

    var pickerLabel: String {
        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedLabel.isEmpty ? id : trimmedLabel
    }
}

typealias FeishuAgentModelOption = AgentModelOption

struct AgentModelCapability: Equatable, Sendable {
    var efforts: [String]
    var supportsFastMode: Bool
}

typealias FeishuAgentModelCapability = AgentModelCapability

struct AgentModelDiscoveryResult: Equatable, Sendable {
    var options: [AgentModelOption]
    var isLive: Bool
    var executableFingerprint: String?

    init(
        options: [AgentModelOption],
        isLive: Bool,
        executableFingerprint: String? = nil
    ) {
        self.options = options
        self.isLive = isLive
        self.executableFingerprint = executableFingerprint
    }
}

typealias FeishuAgentModelDiscoveryResult = AgentModelDiscoveryResult

enum FeishuAgentCLIRunner {
    static let maxOutputBytes = 2 * 1024 * 1024

    static func searchPath(from existingPath: String? = ProcessInfo.processInfo.environment["PATH"]) -> String {
        AgentExecutableLocator.searchPath(from: existingPath)
    }

    static func resolveExecutable(_ name: String, searchPath: String) -> String? {
        AgentExecutableLocator.resolveExecutable(name, searchPath: searchPath)
    }

    static func executableFingerprint(_ name: String, searchPath: String? = nil) -> String? {
        AgentExecutableLocator.executableFingerprint(name, searchPath: searchPath)
    }

    /// Bounded, incrementally-decoded UTF-8 stream accumulator (`O(n)` instead of `O(n^2)` re-decoding).
    final class StreamOutputBuffer: @unchecked Sendable {
        private struct State {
            var decoded = ""
            var pendingUTF8: [UInt8] = []
            var totalBytes = 0
            var truncated = false
            var matchedEarly = false
        }

        private let state = OSAllocatedUnfairLock(initialState: State())
        private let maxBytes: Int

        init(maxBytes: Int = FeishuAgentCLIRunner.maxOutputBytes) {
            self.maxBytes = max(1, maxBytes)
        }

        func append(_ chunk: Data, stopWhenOutputMatches: (@Sendable (String) -> Bool)?) -> Bool {
            guard !chunk.isEmpty else { return false }
            let snapshotForMatcher: String? = state.withLock { s in
                if s.matchedEarly { return nil }
                let remaining = maxBytes - s.totalBytes
                guard remaining > 0 else {
                    s.truncated = true
                    return nil
                }
                let slice = chunk.count > remaining ? chunk.prefix(remaining) : chunk[...]
                if chunk.count > remaining {
                    s.truncated = true
                }
                s.totalBytes += slice.count

                var bytes = s.pendingUTF8
                bytes.append(contentsOf: slice)
                s.pendingUTF8.removeAll(keepingCapacity: true)

                let incompleteTailCount = Self.trailingIncompleteUTF8Count(bytes)
                let completeCount = bytes.count - incompleteTailCount
                if completeCount > 0 {
                    s.decoded.append(String(decoding: bytes[..<completeCount], as: UTF8.self))
                }
                if incompleteTailCount > 0 {
                    s.pendingUTF8.append(contentsOf: bytes[completeCount...])
                }
                return stopWhenOutputMatches != nil ? s.decoded : nil
            }
            if let stopWhenOutputMatches, let snapshotForMatcher, stopWhenOutputMatches(snapshotForMatcher) {
                state.withLock { $0.matchedEarly = true }
                return true
            }
            return false
        }

        var isMatchedEarly: Bool {
            state.withLock { $0.matchedEarly }
        }

        var isTruncated: Bool {
            state.withLock { $0.truncated }
        }

        var byteCount: Int {
            state.withLock { $0.totalBytes }
        }

        func snapshotString() -> String {
            state.withLock { s in
                if s.pendingUTF8.isEmpty {
                    return s.decoded
                }
                return s.decoded + String(decoding: s.pendingUTF8, as: UTF8.self)
            }
        }

        /// Returns 0...3 trailing bytes that start a valid incomplete multi-byte UTF-8 sequence.
        private static func trailingIncompleteUTF8Count(_ bytes: [UInt8]) -> Int {
            let count = bytes.count
            guard count > 0 else { return 0 }
            let maxCheck = min(3, count)
            for back in 1...maxCheck {
                let idx = count - back
                let byte = bytes[idx]
                if (byte & 0xC0) == 0x80 {
                    // Continuation byte; keep scanning back for lead byte.
                    continue
                }
                let expectedLength: Int
                switch byte {
                case 0x00...0x7F:
                    expectedLength = 1
                case 0xC2...0xDF:
                    expectedLength = 2
                case 0xE0...0xEF:
                    expectedLength = 3
                case 0xF0...0xF4:
                    expectedLength = 4
                default:
                    return 0
                }
                return back < expectedLength ? back : 0
            }
            return 0
        }
    }

    /// Reads immediately available bytes from a pipe via POSIX `read(2)` without blocking to fill
    /// `maxBytes` (unlike `FileHandle.read(upToCount:)`) and without ever raising an uncatchable
    /// ObjC `NSFileHandleOperationException` (unlike `FileHandle.availableData`).
    private static func readAvailableNonThrowing(from handle: FileHandle, maxBytes: Int = 65_536) -> Data? {
        let fd = handle.fileDescriptor
        guard fd >= 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: maxBytes)
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n > 0 {
                return Data(buffer[0..<n])
            }
            if n == 0 {
                return nil
            }
            if errno == EINTR {
                continue
            }
            return nil
        }
    }

    /// Async, non-blocking CLI runner using `readabilityHandler` and `terminationHandler`
    /// without blocking any GCD worker thread on `DispatchSemaphore`.
    static func runAsync(
        executable: String,
        arguments: [String],
        stdin: String? = nil,
        environmentOverrides: [String: String] = [:],
        timeout: TimeInterval = 8.0,
        acceptNonZeroExitWithOutput: Bool = false,
        acceptOutputOnTimeout: Bool = false,
        stopWhenOutputMatches: (@Sendable (String) -> Bool)? = nil
    ) async -> String? {
        var env = ProcessInfo.processInfo.environment
        let resolvedSearchPath = searchPath(from: env["PATH"])
        env["PATH"] = resolvedSearchPath
        for (key, value) in environmentOverrides {
            env[key] = value
        }

        guard let executablePath = resolveExecutable(executable, searchPath: resolvedSearchPath) else {
            return nil
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.environment = env

        let outPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = FileHandle.nullDevice

        let inPipe: Pipe?
        if stdin != nil {
            let pipe = Pipe()
            process.standardInput = pipe
            inPipe = pipe
        } else {
            process.standardInput = FileHandle.nullDevice
            inPipe = nil
        }

        let buffer = StreamOutputBuffer()
        let outHandle = outPipe.fileHandleForReading

        struct CompletionState {
            var continuation: CheckedContinuation<String?, Never>?
            var eofReached = false
            var processExited = false
            var resolved = false
            var cancelled = false
            var processStarted = false
            var timeoutTask: Task<Void, Never>?
        }
        let completion = OSAllocatedUnfairLock(initialState: CompletionState())

        @Sendable func terminateSubprocess() {
            guard process.isRunning else { return }
            let pid = process.processIdentifier
            process.terminate()
            Task.detached(priority: .utility) {
                try? await Task.sleep(nanoseconds: 250_000_000)
                if process.isRunning {
                    kill(pid, SIGKILL)
                }
            }
        }

        @Sendable func finish(_ value: String?) {
            let (cont, timeoutTask): (CheckedContinuation<String?, Never>?, Task<Void, Never>?) = completion.withLock { state in
                guard !state.resolved else { return (nil, nil) }
                state.resolved = true
                let c = state.continuation
                state.continuation = nil
                let t = state.timeoutTask
                state.timeoutTask = nil
                return (c, t)
            }
            timeoutTask?.cancel()
            outHandle.readabilityHandler = nil
            cont?.resume(returning: value)
        }

        @Sendable func tryFinishNormally() {
            let output = buffer.snapshotString()
            if process.terminationStatus == 0 {
                finish(output)
            } else if acceptNonZeroExitWithOutput && !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                finish(output)
            } else {
                finish(nil)
            }
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let alreadyCancelled: Bool = completion.withLock { state in
                    if state.cancelled || Task.isCancelled {
                        state.cancelled = true
                        state.resolved = true
                        return true
                    }
                    state.continuation = continuation
                    return false
                }
                if alreadyCancelled {
                    continuation.resume(returning: nil)
                    return
                }

                outHandle.readabilityHandler = { handle in
                    guard let chunk = Self.readAvailableNonThrowing(from: handle) else {
                        handle.readabilityHandler = nil
                        let bothDone = completion.withLock { state -> Bool in
                            state.eofReached = true
                            return state.processExited && !state.resolved
                        }
                        if bothDone {
                            tryFinishNormally()
                        }
                        return
                    }

                    if buffer.append(chunk, stopWhenOutputMatches: stopWhenOutputMatches) {
                        handle.readabilityHandler = nil
                        let output = buffer.snapshotString()
                        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
                        finish(trimmed.isEmpty ? nil : output)
                        terminateSubprocess()
                    }
                }

                process.terminationHandler = { _ in
                    let (shouldFinishNow, shouldScheduleGrace) = completion.withLock { state -> (Bool, Bool) in
                        state.processExited = true
                        if state.resolved { return (false, false) }
                        return (state.eofReached, !state.eofReached)
                    }
                    if shouldFinishNow {
                        tryFinishNormally()
                    } else if shouldScheduleGrace {
                        Task.detached(priority: .utility) {
                            try? await Task.sleep(nanoseconds: 250_000_000)
                            let pending = completion.withLock { !$0.resolved }
                            if pending {
                                outHandle.readabilityHandler = nil
                                tryFinishNormally()
                            }
                        }
                    }
                }

                do {
                    try process.run()
                } catch {
                    finish(nil)
                    return
                }

                let cancelledDuringLaunch: Bool = completion.withLock { state in
                    state.processStarted = true
                    return state.cancelled
                }
                if cancelledDuringLaunch {
                    terminateSubprocess()
                    finish(nil)
                    return
                }

                if let stdin, let inPipe {
                    if let data = stdin.data(using: .utf8) {
                        try? inPipe.fileHandleForWriting.write(contentsOf: data)
                    }
                    try? inPipe.fileHandleForWriting.close()
                }

                let timeoutNanos = UInt64(max(0.05, timeout) * 1_000_000_000)
                let timeoutTask = Task.detached(priority: .utility) {
                    try? await Task.sleep(nanoseconds: timeoutNanos)
                    guard !Task.isCancelled else { return }
                    let stillPending = completion.withLock { !$0.resolved }
                    guard stillPending else { return }
                    outHandle.readabilityHandler = nil
                    if process.isRunning {
                        let pid = process.processIdentifier
                        process.terminate()
                        try? await Task.sleep(nanoseconds: 200_000_000)
                        if process.isRunning {
                            kill(pid, SIGKILL)
                        }
                    }
                    if acceptOutputOnTimeout {
                        let partial = buffer.snapshotString()
                        if !partial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            finish(partial)
                            return
                        }
                    }
                    finish(nil)
                }
                completion.withLock { state in
                    if state.resolved {
                        timeoutTask.cancel()
                    } else {
                        state.timeoutTask = timeoutTask
                    }
                }
            }
        } onCancel: {
            let (cont, timeoutTask, shouldTerminate): (CheckedContinuation<String?, Never>?, Task<Void, Never>?, Bool) = completion.withLock { state in
                state.cancelled = true
                let shouldTerm = state.processStarted
                if state.resolved {
                    return (nil, nil, shouldTerm)
                }
                state.resolved = true
                let c = state.continuation
                state.continuation = nil
                let t = state.timeoutTask
                state.timeoutTask = nil
                return (c, t, shouldTerm)
            }
            timeoutTask?.cancel()
            outHandle.readabilityHandler = nil
            if shouldTerminate {
                terminateSubprocess()
            }
            cont?.resume(returning: nil)
        }
    }

    static func run(
        executable: String,
        arguments: [String],
        stdin: String? = nil,
        environmentOverrides: [String: String] = [:],
        timeout: TimeInterval = 8.0,
        acceptNonZeroExitWithOutput: Bool = false,
        acceptOutputOnTimeout: Bool = false,
        stopWhenOutputMatches: (@Sendable (String) -> Bool)? = nil
    ) -> String? {
        var env = ProcessInfo.processInfo.environment
        let resolvedSearchPath = searchPath(from: env["PATH"])
        env["PATH"] = resolvedSearchPath
        for (key, value) in environmentOverrides {
            env[key] = value
        }

        guard let executablePath = resolveExecutable(executable, searchPath: resolvedSearchPath) else {
            return nil
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.environment = env

        let outPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = FileHandle.nullDevice

        let inPipe: Pipe?
        if stdin != nil {
            let pipe = Pipe()
            process.standardInput = pipe
            inPipe = pipe
        } else {
            process.standardInput = FileHandle.nullDevice
            inPipe = nil
        }

        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            finished.signal()
        }

        do {
            try process.run()
        } catch {
            return nil
        }

        if let stdin, let inPipe {
            if let data = stdin.data(using: .utf8) {
                try? inPipe.fileHandleForWriting.write(contentsOf: data)
            }
            try? inPipe.fileHandleForWriting.close()
        }

        let buffer = StreamOutputBuffer()
        let readerDone = DispatchSemaphore(value: 0)
        let outHandle = outPipe.fileHandleForReading
        DispatchQueue.global(qos: .utility).async {
            defer { readerDone.signal() }
            while let chunk = Self.readAvailableNonThrowing(from: outHandle) {
                if buffer.append(chunk, stopWhenOutputMatches: stopWhenOutputMatches) {
                    finished.signal()
                    break
                }
            }
        }

        let timedOut = finished.wait(timeout: .now() + timeout) == .timedOut
        if buffer.isMatchedEarly {
            if process.isRunning {
                process.terminate()
                let pid = process.processIdentifier
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.35) {
                    if process.isRunning {
                        kill(pid, SIGKILL)
                    }
                }
            }
            let output = buffer.snapshotString()
            return output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : output
        }

        if timedOut {
            process.terminate()
            _ = finished.wait(timeout: .now() + 0.3)
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
            _ = readerDone.wait(timeout: .now() + 0.3)
            if acceptOutputOnTimeout {
                let partial = buffer.snapshotString()
                if !partial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return partial
                }
            }
            return nil
        }

        _ = readerDone.wait(timeout: .now() + 0.5)
        let output = buffer.snapshotString()
        if process.terminationStatus == 0 {
            return output
        }
        if acceptNonZeroExitWithOutput && !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return output
        }
        return nil
    }
}

enum AgentModelCatalog {
    static let defaultModelSentinel = AgentModelValidation.defaultModelSentinel
    static let customModelSentinel = AgentModelValidation.customModelSentinel
    static let defaultEffortSentinel = AgentModelValidation.defaultEffortSentinel
    static let maxDisplayedModels = 96

    private static let claudeListModelsRequestID = "fugue-feishu-list-models"
    private static let antigravityEffortLabelSuffixRegex: NSRegularExpression = compileStaticRegex(
        #"\s*\((?:none|minimal|low|medium|high|xhigh|extra\s+high|extra|max|ultra)\)\s*$"#,
        options: [.caseInsensitive]
    )

    static func splitAntigravityEmbeddedEffort(_ modelID: String) -> (baseID: String, effort: String)? {
        AgentModelValidation.splitAntigravityEmbeddedEffort(modelID)
    }

    static func antigravityModelHasEmbeddedEffort(_ modelID: String) -> Bool {
        AgentModelValidation.antigravityModelHasEmbeddedEffort(modelID)
    }

    private static func stripAntigravityEffortSuffixFromLabel(_ label: String) -> String {
        let ns = label as NSString
        let stripped = antigravityEffortLabelSuffixRegex
            .stringByReplacingMatches(in: label, range: NSRange(location: 0, length: ns.length), withTemplate: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stripped.isEmpty ? label : stripped
    }

    static func isSafeModelID(_ value: String) -> Bool {
        AgentModelValidation.isSafeModelID(value)
    }

    static func isSafeEffort(_ value: String) -> Bool {
        AgentModelValidation.isSafeEffort(value)
    }

    static func effortDisplayLabel(for token: String) -> String {
        switch token.lowercased() {
        case "none": return L("None")
        case "minimal": return L("Minimal")
        case "low": return L("Low")
        case "medium": return L("Medium")
        case "high": return L("High")
        case "xhigh": return L("Extra High")
        case "max": return L("Max")
        case "ultra": return L("Ultra")
        default:
            return token.replacingOccurrences(of: "-", with: " ").capitalized
        }
    }

    static func executableFingerprint(for agent: FeishuLauncherAgent) -> String? {
        switch agent {
        case .codex:
            return FeishuAgentCLIRunner.executableFingerprint("codex")
        case .traex:
            return FeishuAgentCLIRunner.executableFingerprint("traex")
        case .claude:
            return FeishuAgentCLIRunner.executableFingerprint("claude")
        case .antigravity:
            return FeishuAgentCLIRunner.executableFingerprint("agy")
        case .cursor:
            return FeishuAgentCLIRunner.executableFingerprint("cursor-agent")
        }
    }

    private static func encodeCompactJSON(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) else {
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// Async model catalog discovery using non-blocking `FeishuAgentCLIRunner.runAsync` and structured concurrency.
    static func discoverCatalogAsync(
        for agent: FeishuLauncherAgent,
        timeout: TimeInterval = 15.0
    ) async -> FeishuAgentModelDiscoveryResult {
        let fingerprint = executableFingerprint(for: agent)
        switch agent {
        case .codex:
            if let out = await FeishuAgentCLIRunner.runAsync(
                executable: "codex",
                arguments: ["debug", "models", "--bundled"],
                timeout: min(timeout, 8.0)
            ) {
                let parsed = parseCodex(out)
                if !parsed.isEmpty {
                    return FeishuAgentModelDiscoveryResult(
                        options: parsed,
                        isLive: true,
                        executableFingerprint: fingerprint
                    )
                }
            }
            return FeishuAgentModelDiscoveryResult(
                options: staticFallback(for: .codex),
                isLive: false,
                executableFingerprint: fingerprint
            )

        case .traex:
            for args in [["debug", "models"], ["debug", "models", "--bundled"]] {
                if let out = await FeishuAgentCLIRunner.runAsync(
                    executable: "traex",
                    arguments: args,
                    timeout: min(timeout, 8.0)
                ) {
                    let parsed = parseCodex(out)
                    if !parsed.isEmpty {
                        return FeishuAgentModelDiscoveryResult(
                            options: parsed,
                            isLive: true,
                            executableFingerprint: fingerprint
                        )
                    }
                }
            }
            return FeishuAgentModelDiscoveryResult(
                options: staticFallback(for: .traex),
                isLive: false,
                executableFingerprint: fingerprint
            )

        case .claude:
            let settingsJSON = encodeCompactJSON([
                "disableAllHooks": true,
                "enabledPlugins": [String: Any]()
            ])
            let args = [
                "--print", "--verbose",
                "--input-format", "stream-json",
                "--output-format", "stream-json",
                "--strict-mcp-config",
                "--no-session-persistence",
                "--setting-sources", "user",
                "--settings", settingsJSON
            ]
            let requestLine = encodeCompactJSON([
                "type": "control_request",
                "request_id": claudeListModelsRequestID,
                "request": ["subtype": "list_models"]
            ]) + "\n"
            if let out = await FeishuAgentCLIRunner.runAsync(
                executable: "claude",
                arguments: args,
                stdin: requestLine,
                timeout: max(timeout, 12.0),
                acceptNonZeroExitWithOutput: true,
                acceptOutputOnTimeout: true,
                stopWhenOutputMatches: { partial in
                    if let parsed = parseClaudeListModels(partial), !parsed.isEmpty {
                        return true
                    }
                    return false
                }
            ), let live = parseClaudeListModels(out), !live.isEmpty {
                return FeishuAgentModelDiscoveryResult(
                    options: live,
                    isLive: true,
                    executableFingerprint: fingerprint
                )
            }
            let helpOut = await FeishuAgentCLIRunner.runAsync(
                executable: "claude",
                arguments: ["--help"],
                timeout: min(timeout, 3.0)
            )
            return FeishuAgentModelDiscoveryResult(
                options: claudeStaticCatalog(helpOutput: helpOut),
                isLive: false,
                executableFingerprint: fingerprint
            )

        case .antigravity:
            async let helpOut = FeishuAgentCLIRunner.runAsync(
                executable: "agy",
                arguments: ["--help"],
                timeout: min(timeout, 3.0)
            )
            async let modelsOut = FeishuAgentCLIRunner.runAsync(
                executable: "agy",
                arguments: ["models"],
                timeout: max(timeout, 18.0)
            )
            let (resolvedHelp, resolvedModels) = await (helpOut, modelsOut)
            if let out = resolvedModels {
                let parsed = parseAntigravity(out, helpOutput: resolvedHelp)
                if !parsed.isEmpty {
                    return FeishuAgentModelDiscoveryResult(
                        options: parsed,
                        isLive: true,
                        executableFingerprint: fingerprint
                    )
                }
            }
            return FeishuAgentModelDiscoveryResult(
                options: staticFallback(for: .antigravity),
                isLive: false,
                executableFingerprint: fingerprint
            )

        case .cursor:
            if let out = await FeishuAgentCLIRunner.runAsync(
                executable: "cursor-agent",
                arguments: ["models"],
                timeout: max(timeout, 15.0)
            ) {
                let parsed = parseCursor(out)
                if !parsed.isEmpty {
                    return FeishuAgentModelDiscoveryResult(
                        options: parsed,
                        isLive: true,
                        executableFingerprint: fingerprint
                    )
                }
            }
            return FeishuAgentModelDiscoveryResult(
                options: staticFallback(for: .cursor),
                isLive: false,
                executableFingerprint: fingerprint
            )
        }
    }

    static func staticFallback(for agent: FeishuLauncherAgent) -> [FeishuAgentModelOption] {
        switch agent {
        case .codex:
            let full = ["low", "medium", "high", "xhigh", "max", "ultra"]
            let five = ["low", "medium", "high", "xhigh", "max"]
            let four = ["low", "medium", "high", "xhigh"]
            return [
                FeishuAgentModelOption(id: "gpt-6.1-sol", label: "GPT-6.1-Sol", efforts: full, supportsFastMode: true),
                FeishuAgentModelOption(id: "gpt-6.1-terra", label: "GPT-6.1-Terra", efforts: full, supportsFastMode: true),
                FeishuAgentModelOption(id: "gpt-6-astra", label: "GPT-6-Astra", efforts: full, supportsFastMode: true),
                FeishuAgentModelOption(id: "gpt-5.6-sol", label: "GPT-5.6-Sol", efforts: full, supportsFastMode: true),
                FeishuAgentModelOption(id: "gpt-5.6-terra", label: "GPT-5.6-Terra", efforts: full, supportsFastMode: true),
                FeishuAgentModelOption(id: "gpt-5.6-luna", label: "GPT-5.6-Luna", efforts: five, supportsFastMode: true),
                FeishuAgentModelOption(id: "gpt-5.4", label: "GPT-5.4", efforts: four, supportsFastMode: true)
            ]
        case .traex:
            let four = ["low", "medium", "high", "xhigh"]
            let five = ["low", "medium", "high", "xhigh", "max"]
            return [
                FeishuAgentModelOption(id: "Seed-Evolving", label: "Seed-Evolving", efforts: [], supportsFastMode: false),
                FeishuAgentModelOption(id: "GPT-6.1-Sol", label: "GPT-6.1-Sol", efforts: four, supportsFastMode: false),
                FeishuAgentModelOption(id: "GPT-6-Astra", label: "GPT-6-Astra", efforts: four, supportsFastMode: false),
                FeishuAgentModelOption(id: "DeepSeek-V4.1-Flash", label: "DeepSeek-V4.1-Flash", efforts: ["low", "medium", "high", "max"], supportsFastMode: false),
                FeishuAgentModelOption(id: "GPT-5.6-Sol", label: "GPT-5.6-Sol", efforts: five, supportsFastMode: true),
                FeishuAgentModelOption(id: "GPT-5.6-Terra", label: "GPT-5.6-Terra", efforts: five, supportsFastMode: true),
                FeishuAgentModelOption(id: "GPT-5.6-Luna", label: "GPT-5.6-Luna", efforts: five, supportsFastMode: true)
            ]
        case .claude:
            return claudeStaticCatalog(helpOutput: nil)
        case .antigravity:
            let three = ["low", "medium", "high"]
            let four = ["low", "medium", "high", "xhigh"]
            return [
                FeishuAgentModelOption(id: "gemini-4-carbon", label: "Gemini 4 Carbon", efforts: three),
                FeishuAgentModelOption(id: "gemini-4-argon", label: "Gemini 4 Argon", efforts: three),
                FeishuAgentModelOption(id: "gemini-4-hydrogen", label: "Gemini 4 Hydrogen", efforts: four),
                FeishuAgentModelOption(id: "gemini-pro-orchestrator", label: "Orchestrator (Carbon)", efforts: []),
                FeishuAgentModelOption(id: "gemini-pro-orchestrator-argon", label: "Orchestrator (Argon)", efforts: []),
                FeishuAgentModelOption(id: "gemini-3.8-flash", label: "Gemini 3.8 Flash", efforts: three),
                FeishuAgentModelOption(id: "claude-opus-5-5", label: "Claude Opus 5.5", efforts: three),
                FeishuAgentModelOption(id: "claude-sonnet-5-5", label: "Claude Sonnet 5.5", efforts: three),
                FeishuAgentModelOption(id: "gpt-oss-120b-medium", label: "GPT-OSS 120B (Medium)", efforts: [])
            ]
        case .cursor:
            return [FeishuAgentModelOption(id: "auto", label: "Auto", isDefault: true)]
        }
    }

    static func parseCodex(_ output: String) -> [FeishuAgentModelOption] {
        guard let data = output.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = root["models"] as? [[String: Any]] else {
            return []
        }
        var seen = Set<String>()
        return models.compactMap { entry in
            guard let slug = (entry["slug"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  isSafeModelID(slug),
                  (entry["visibility"] as? String) != "hide",
                  seen.insert(slug).inserted else {
                return nil
            }
            let displayName = (entry["display_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let label = displayName.isEmpty ? slug : displayName
            var seenEfforts = Set<String>()
            let efforts = ((entry["supported_reasoning_levels"] as? [[String: Any]]) ?? []).compactMap { level -> String? in
                guard let raw = (level["effort"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      isSafeEffort(raw),
                      seenEfforts.insert(raw).inserted else {
                    return nil
                }
                return raw
            }
            let tiers = (entry["service_tiers"] as? [[String: Any]]) ?? []
            let extraSpeed = (entry["additional_speed_tiers"] as? [String]) ?? []
            let fast = tiers.contains { ($0["id"] as? String) == "priority" } || extraSpeed.contains("priority")
            return FeishuAgentModelOption(
                id: slug,
                label: label,
                efforts: efforts,
                isDefault: false,
                supportsFastMode: fast
            )
        }
    }

    static func parseClaudeListModels(_ output: String, expectedRequestID: String? = nil) -> [FeishuAgentModelOption]? {
        let reqID = expectedRequestID ?? claudeListModelsRequestID
        for line in output.split(whereSeparator: \.isNewline) {
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["type"] as? String == "control_response",
                  let envelope = object["response"] as? [String: Any] else {
                continue
            }
            if let actualReqID = envelope["request_id"] as? String,
               !reqID.isEmpty,
               actualReqID != reqID {
                continue
            }
            guard envelope["subtype"] as? String == "success",
                  let payload = envelope["response"] as? [String: Any],
                  let rows = payload["models"] as? [[String: Any]] else {
                return nil
            }

            var entries: [FeishuAgentModelOption] = []
            var defaultRow: (id: String, efforts: [String], fast: Bool)?

            for row in rows {
                guard (row["disabled"] as? Bool) != true else { continue }
                let value = (row["value"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let resolved = (row["resolvedModel"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let id = resolved.isEmpty ? value : resolved
                guard isSafeModelID(id) else { continue }

                var seenEfforts = Set<String>()
                let efforts: [String]
                if (row["supportsEffort"] as? Bool) == false {
                    efforts = []
                } else {
                    efforts = ((row["supportedEffortLevels"] as? [String]) ?? []).compactMap { token in
                        let clean = token.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard isSafeEffort(clean), seenEfforts.insert(clean).inserted else { return nil }
                        return clean
                    }
                }
                let fast = (row["supportsFastMode"] as? Bool) == true

                if value == "default" {
                    defaultRow = (id: id, efforts: efforts, fast: fast)
                    continue
                }

                guard !entries.contains(where: { $0.id == id }) else { continue }
                let rawDisplayName = (row["displayName"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let finalLabel = claudeDisplayLabel(displayName: rawDisplayName, id: id)
                entries.append(FeishuAgentModelOption(
                    id: id,
                    label: finalLabel,
                    efforts: efforts,
                    isDefault: false,
                    supportsFastMode: fast
                ))
            }

            if let defaultRow {
                if let idx = entries.firstIndex(where: { $0.id == defaultRow.id }) {
                    entries[idx].isDefault = true
                    if defaultRow.fast {
                        entries[idx].supportsFastMode = true
                    }
                } else {
                    entries.insert(FeishuAgentModelOption(
                        id: defaultRow.id,
                        label: defaultRow.id,
                        efforts: defaultRow.efforts,
                        isDefault: true,
                        supportsFastMode: defaultRow.fast
                    ), at: 0)
                }
            }
            return entries
        }
        return nil
    }

    static func claudeStaticCatalog(helpOutput: String?) -> [FeishuAgentModelOption] {
        let full = ["low", "medium", "high", "xhigh", "max"]
        let noXHigh = ["low", "medium", "high", "max"]
        let advertised: Set<String>? = {
            guard let helpOutput, !helpOutput.isEmpty else { return nil }
            let parsed = parseHelpEfforts(helpOutput, flag: "--effort")
            return parsed.isEmpty ? nil : Set(parsed)
        }()

        let rows: [(id: String, label: String, efforts: [String], isDefault: Bool, fast: Bool)] = [
            ("claude-opus-5-6", "Opus 5.6", full, false, true),
            ("claude-sonnet-5-6", "Sonnet 5.6", full, false, false),
            ("claude-opus-5-5", "Opus 5.5", full, true, true),
            ("claude-fable-5-2", "Fable 5.2", full, false, true),
            ("claude-sonnet-5-5", "Sonnet 5.5", full, false, false),
            ("claude-haiku-5-5", "Haiku 5.5", full, false, false),
            ("claude-fable-5-1", "Fable 5.1", full, false, false),
            ("claude-opus-5", "Opus 5", full, false, true),
            ("claude-sonnet-5", "Sonnet 5", full, false, false),
            ("claude-fable-5", "Fable 5", full, false, false),
            ("claude-opus-4-8", "Opus 4.8", full, false, true),
            ("claude-opus-4-7", "Opus 4.7", full, false, true),
            ("claude-opus-4-6", "Opus 4.6", noXHigh, false, true),
            ("claude-sonnet-4-6", "Sonnet 4.6", noXHigh, false, false),
            ("claude-haiku-4-5-20251001", "Haiku 4.5", [], false, false)
        ]

        return rows.map { row in
            let filteredEfforts = advertised.map { adv in row.efforts.filter(adv.contains) } ?? row.efforts
            return FeishuAgentModelOption(
                id: row.id,
                label: row.label,
                efforts: filteredEfforts,
                isDefault: row.isDefault,
                supportsFastMode: row.fast
            )
        }
    }

    static func parseAntigravity(_ output: String, helpOutput: String? = nil) -> [FeishuAgentModelOption] {
        let parsedHelpEfforts = helpOutput.map { parseHelpEfforts($0, flag: "--effort") } ?? []
        let allowedEfforts = parsedHelpEfforts.isEmpty ? nil : Set(parsedHelpEfforts)
        let normalized = AgentTranscriptExtractor.stripANSI(output)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var seen = Set<String>()
        let rawRows: [(id: String, label: String)] = normalized.split(whereSeparator: \.isNewline).compactMap { rawLine in
            let trimmedLine = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedLine.isEmpty, !trimmedLine.hasSuffix("...") else { return nil }
            let parts = trimmedLine.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard let first = parts.first else { return nil }
            let id = String(first)
            // Real Antigravity model slugs always contain `-` or `/` (e.g. `gemini-4-carbon-medium`),
            // avoiding accidental capture of status words.
            guard isSafeModelID(id), (id.contains("-") || id.contains("/")), seen.insert(id).inserted else {
                return nil
            }
            let label = parts.count > 1
                ? String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
                : id
            return (id: id, label: label.isEmpty ? id : label)
        }

        // Group multi-effort model families (e.g. `gemini-4-carbon-{low,medium,high}`) into their base model
        // (`gemini-4-carbon`) paired with Reasoning Effort choices, matching `agy`'s own ACP configOptions.
        var effortsByBase: [String: Set<String>] = [:]
        for row in rawRows {
            if let split = splitAntigravityEmbeddedEffort(row.id) {
                effortsByBase[split.baseID, default: []].insert(split.effort)
            }
        }

        var emittedBases = Set<String>()
        var options: [FeishuAgentModelOption] = []
        for row in rawRows {
            if let split = splitAntigravityEmbeddedEffort(row.id),
               let grouped = effortsByBase[split.baseID],
               grouped.count >= 2 {
                guard emittedBases.insert(split.baseID).inserted else { continue }
                let orderedEfforts = AgentModelValidation.canonicalAntigravityEffortOrder.filter { token in
                    grouped.contains(token) && (allowedEfforts?.contains(token) ?? true)
                }
                options.append(FeishuAgentModelOption(
                    id: split.baseID,
                    label: stripAntigravityEffortSuffixFromLabel(row.label),
                    efforts: orderedEfforts,
                    isDefault: false,
                    supportsFastMode: false
                ))
            } else if !emittedBases.contains(row.id) {
                options.append(FeishuAgentModelOption(
                    id: row.id,
                    label: row.label,
                    efforts: [],
                    isDefault: false,
                    supportsFastMode: false
                ))
            }
        }
        return options
    }

    /// `cursor-agent models` prints `<id> - <label>` rows (`auto - Auto (default)`); the effort and
    /// speed variants are separate IDs, kept as separate choices.
    static func parseCursor(_ output: String) -> [FeishuAgentModelOption] {
        let normalized = AgentTranscriptExtractor.stripANSI(output)
            .replacingOccurrences(of: "\r", with: "\n")
        var seen = Set<String>()
        return normalized.split(whereSeparator: \.isNewline).compactMap { rawLine in
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard let separator = line.range(of: " - ") else { return nil }
            let id = String(line[..<separator.lowerBound])
            guard isSafeModelID(id), seen.insert(id).inserted else { return nil }
            var label = String(line[separator.upperBound...])
                .unicodeScalars.filter { !CharacterSet(charactersIn: "\u{200B}\u{200C}\u{200D}\u{FEFF}").contains($0) }
                .reduce(into: "") { $0.unicodeScalars.append($1) }
                .replacingOccurrences(of: "  ", with: " ")
                .trimmingCharacters(in: .whitespaces)
            let isDefault = label.hasSuffix("(default)") || label.hasSuffix("(current)")
            for suffix in ["(default)", "(current)"] where label.hasSuffix(suffix) {
                label = String(label.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
            }
            return FeishuAgentModelOption(id: id, label: label.isEmpty ? id : label, isDefault: isDefault)
        }
    }

    static func capability(
        for agent: FeishuLauncherAgent,
        modelSelection: String,
        catalog: [FeishuAgentModelOption]
    ) -> FeishuAgentModelCapability {
        let normalized = modelSelection.trimmingCharacters(in: .whitespacesAndNewlines)
        if !normalized.isEmpty,
           normalized != defaultModelSentinel,
           normalized != customModelSentinel,
           let matched = catalog.first(where: { $0.id == normalized }) {
            return FeishuAgentModelCapability(
                efforts: matched.efforts,
                supportsFastMode: matched.supportsFastMode
            )
        }

        if normalized == customModelSentinel {
            switch agent {
            case .codex, .traex:
                return FeishuAgentModelCapability(
                    efforts: ["low", "medium", "high", "xhigh", "max", "ultra"],
                    supportsFastMode: true
                )
            case .claude:
                return FeishuAgentModelCapability(
                    efforts: ["low", "medium", "high", "xhigh", "max"],
                    supportsFastMode: true
                )
            case .antigravity:
                return FeishuAgentModelCapability(
                    efforts: ["low", "medium", "high", "xhigh", "max"],
                    supportsFastMode: false
                )
            case .cursor:
                return FeishuAgentModelCapability(efforts: [], supportsFastMode: false)
            }
        }

        // Default model (`"default"` / `""`): offer CLI-default capabilities so users can adjust
        // Reasoning Effort & Fast Mode even without overriding the CLI's default model.
        switch agent {
        case .codex, .traex:
            let ref = catalog.first(where: \.isDefault) ?? catalog.first
            return FeishuAgentModelCapability(
                efforts: ref?.efforts ?? ["low", "medium", "high", "xhigh", "max", "ultra"],
                supportsFastMode: catalog.isEmpty ? true : catalog.contains(where: \.supportsFastMode)
            )
        case .claude:
            if let def = catalog.first(where: \.isDefault) ?? catalog.first {
                return FeishuAgentModelCapability(
                    efforts: def.efforts,
                    supportsFastMode: def.supportsFastMode
                )
            }
            return FeishuAgentModelCapability(
                efforts: ["low", "medium", "high", "xhigh", "max"],
                supportsFastMode: true
            )
        case .antigravity:
            return FeishuAgentModelCapability(
                efforts: catalog.first(where: { !$0.efforts.isEmpty })?.efforts ?? ["low", "medium", "high"],
                supportsFastMode: false
            )
        case .cursor:
            return FeishuAgentModelCapability(efforts: [], supportsFastMode: false)
        }
    }

    private static func claudeDisplayLabel(displayName: String, id: String) -> String {
        guard !displayName.isEmpty else { return id }
        guard !displayName.contains(where: \.isNumber), let version = claudeVersion(of: id) else {
            return displayName
        }
        return "\(displayName) \(version)"
    }

    private static func claudeVersion(of id: String) -> String? {
        let base = id.split(separator: "[", maxSplits: 1).first.map(String.init) ?? id
        let parts = base.split(separator: "-").map(String.init)
        let isNum: (String) -> Bool = { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
        guard let start = parts.firstIndex(where: isNum) else { return nil }
        let nums = parts[start...].prefix { isNum($0) && $0.count <= 2 }
        return nums.isEmpty ? nil : nums.joined(separator: ".")
    }

    private static func parseHelpEfforts(_ output: String, flag: String) -> [String] {
        guard let range = output.range(of: flag) else { return [] }
        let tail = output[range.lowerBound...]
        guard let open = tail.firstIndex(of: "("),
              let close = tail[open...].firstIndex(of: ")") else {
            return []
        }
        let inner = tail[tail.index(after: open)..<close]
        var seen = Set<String>()
        return inner
            .split { $0 == "," || $0 == "|" }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { isSafeEffort($0) && seen.insert($0).inserted }
    }

}

typealias FeishuAgentModelCatalog = AgentModelCatalog
