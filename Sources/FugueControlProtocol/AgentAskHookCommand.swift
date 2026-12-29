import Darwin
import Foundation
import FugueConfigurationValue

/// Implements `fugue __internal ask-hook --agent claude|agy [--phase pre|post]` inside the
/// lightweight `FugueCLI` executable.
///
/// Design invariants (simultaneous dual-surface mode):
/// - Non-blocking: sends a fast synchronous `ask_open` (PreToolUse) or `ask_close` (PostToolUse /
///   PostToolUseFailure) notification to Fugue and immediately exits `0` with empty stdout `""`.
/// - Never blocks or denies the host CLI tool call, so the native terminal picker opens immediately
///   alongside the Feishu interactive card; whichever surface submits first wins.
/// - Never emits `{}` for Antigravity (agy treats `{}` on PreToolUse as an empty deny).
public enum AgentAskHookCommand: Sendable {
    public static let maxStdinBytes = 512 * 1024
    public static let defaultStdinTimeoutMs: Int32 = 2_000

    public enum Phase: String, Equatable, Sendable {
        case pre
        case post
    }

    public struct Options: Equatable, Sendable {
        public var agent: String?
        public var phase: Phase?

        public init(agent: String? = nil, phase: Phase? = nil) {
            self.agent = agent
            self.phase = phase
        }
    }

    public static func parseOptions(_ arguments: [String]) -> Options {
        var agent: String?
        var phase: Phase?
        var index = 0
        while index < arguments.count {
            let token = arguments[index]
            if token == "--agent", index + 1 < arguments.count {
                agent = ControlCLIParser.normalizeCodingAgent(arguments[index + 1]) ?? arguments[index + 1].lowercased()
                index += 2
            } else if token.hasPrefix("--agent=") {
                let raw = String(token.dropFirst("--agent=".count))
                agent = ControlCLIParser.normalizeCodingAgent(raw) ?? raw.lowercased()
                index += 1
            } else if token == "--phase", index + 1 < arguments.count {
                phase = Phase(rawValue: arguments[index + 1].lowercased())
                index += 2
            } else if token.hasPrefix("--phase=") {
                phase = Phase(rawValue: String(token.dropFirst("--phase=".count)).lowercased())
                index += 1
            } else {
                index += 1
            }
        }
        return Options(agent: agent, phase: phase)
    }

    /// Runs the hook command. Optional `stdinData` / `exchange` seams allow deterministic unit testing.
    public static func run(
        arguments: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        stdinData: Data? = nil,
        exchange: ((_ request: LocalControlRequest, _ socketPath: String) throws -> [String: Any])? = nil
    ) -> Int32 {
        let options = parseOptions(arguments)
        let rawStdin = stdinData ?? readBoundedStdinIfPiped(
            maxBytes: maxStdinBytes,
            totalTimeoutMs: defaultStdinTimeoutMs
        )

        // Outside a Fugue pane, exit immediately with empty stdout so the host CLI opens its native picker.
        guard let rawPane = environment[ControlProtocolConstants.paneEnvKey]?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !rawPane.isEmpty,
              let socketPath = try? UnixLineControlClient.discover(environment: environment),
              !socketPath.isEmpty else {
            return 0
        }

        let blockID = rawPane.hasPrefix("block:") || UUID(uuidString: rawPane) == nil ? rawPane : "block:" + rawPane
        let resolvedPhase = options.phase ?? inferPhase(from: rawStdin)

        let request: LocalControlRequest
        switch resolvedPhase {
        case .pre:
            let parsed: ParsedAgentAskHookPayload?
            switch options.agent {
            case "claude":
                parsed = AgentAskAdapter.parseClaudePreToolUse(data: rawStdin)
            case "agy":
                parsed = AgentAskAdapter.parseAgyPreToolUse(data: rawStdin)
            default:
                parsed = AgentAskAdapter.parseClaudePreToolUse(data: rawStdin)
                    ?? AgentAskAdapter.parseAgyPreToolUse(data: rawStdin)
            }
            guard let parsed,
                  let questionsJSON = AgentAskAdapter.encodeQuestionsJSON(parsed.questions) else {
                return 0
            }
            var args: [String: ConfigurationValue] = [
                "agent": .string(parsed.agent),
                "hook_event_name": .string(parsed.hookEventName),
                "questions_json": .string(questionsJSON),
            ]
            if let callID = parsed.callID {
                args["call_id"] = .string(callID)
            }
            request = LocalControlRequest(op: "ask_open", block: blockID, args: args)

        case .post:
            let parsed: ParsedAgentAskPostToolUsePayload?
            switch options.agent {
            case "claude":
                parsed = AgentAskAdapter.parseClaudePostToolUse(data: rawStdin)
            case "agy":
                parsed = AgentAskAdapter.parseAgyPostToolUse(data: rawStdin)
            default:
                parsed = AgentAskAdapter.parseClaudePostToolUse(data: rawStdin)
                    ?? AgentAskAdapter.parseAgyPostToolUse(data: rawStdin)
            }
            guard let parsed else {
                return 0
            }
            var args: [String: ConfigurationValue] = [
                "agent": .string(parsed.agent),
                "hook_event_name": .string(parsed.hookEventName),
                "failed": .bool(parsed.failed),
            ]
            if let callID = parsed.callID {
                args["call_id"] = .string(callID)
            }
            if let summary = parsed.answerSummary {
                args["summary"] = .string(summary)
            }
            request = LocalControlRequest(op: "ask_close", block: blockID, args: args)
        }

        do {
            if let exchange {
                _ = try exchange(request, socketPath)
            } else {
                _ = try UnixLineControlClient.exchange(request, path: socketPath)
            }
        } catch {
            // Unreachable daemon or socket error -> silent passthrough.
        }
        return 0
    }

    private static func inferPhase(from data: Data) -> Phase {
        guard !data.isEmpty,
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return .pre
        }
        let eventName = (root["hook_event_name"] as? String)
            ?? (root["hookEventName"] as? String)
            ?? ""
        if eventName == "PostToolUse" || eventName == "PostToolUseFailure" {
            return .post
        }
        return .pre
    }

    private static func readBoundedStdinIfPiped(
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
                break
            }
        }
        return result
    }
}
