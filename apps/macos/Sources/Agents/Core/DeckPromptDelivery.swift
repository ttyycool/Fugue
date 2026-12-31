import Darwin
import Foundation

/// How a prompt from Deck's composer reaches an agent running in a terminal tab.
///
/// Typed input: Codex and TRAE take a burst of characters that arrives faster than anyone types
/// as a paste, and an Enter that follows such a burst within 120 ms becomes a newline in the
/// input instead of sending it (`PASTE_ENTER_SUPPRESS_WINDOW` in their TUI). Deck wrote the text
/// and pressed Enter 35 ms later, so TRAE and Codex showed the prompt with an empty line under
/// it and sent nothing. Enter now comes `submitDelay` after the text, for every agent: a pause
/// before Enter is what a person does, and no agent treats it differently.
///
/// A fixed pause still lost prompts: a busy TUI (or one handed a long prompt) reads the text late,
/// together with the Enter (user report 2026-12-19, Codex in the web Agents mode). A server with
/// `block.submit_prompt` types the prompt itself and presses Enter once its screen of the terminal
/// shows the text and has been still (`fugue_conversations::agent_input`, also behind the web page and
/// Feishu); Deck asks it to (`typeAndSubmit`), and keeps the pause for an older server.
///
/// The agent's own queue: Codex and TRAE have `queue --thread <id> --message <text>`, which
/// hands a message to the session's app-server; a running TUI starts it at once when idle (and
/// after the current turn when busy), as if it was typed, without depending on the TUI's key
/// handling or on what is half-typed in its input. Deck uses it for a local tab whose thread
/// it can name, and types the prompt otherwise.
public enum DeckPromptDelivery {
    /// Between a prompt's text and its Enter. Longer than Codex/TRAE's 120 ms paste window,
    /// with room for the two writes to be delivered apart.
    public static let submitDelay: TimeInterval = 0.25
    public static var submitDelayNanoseconds: UInt64 { UInt64(submitDelay * 1_000_000_000) }

    /// Types `text` (a prompt, or a command such as `/model x` or `/name `) into a terminal agent
    /// and presses Enter once, so that the agent submits it. `serverSubmit`: the terminal's server
    /// has `block.submit_prompt` (`DeckServerFeatureName.submitPrompt`), which types it and presses
    /// Enter once the text shows; nil for an older server: the text, `submitDelay`, Enter. An
    /// empty text is Enter alone. Never for keys (an approval's `y`, arrows): those go as they are.
    public static func typeAndSubmit(
        _ text: String,
        serverSubmit: (@Sendable (String) async throws -> Void)?,
        write: @Sendable (String) async throws -> Void,
        enter: @Sendable () async throws -> Void
    ) async throws {
        guard !text.isEmpty else {
            try await enter()
            return
        }
        if let serverSubmit {
            try await serverSubmit(text)
            return
        }
        try await write(text)
        try? await Task.sleep(nanoseconds: submitDelayNanoseconds)
        try await enter()
    }

    /// A terminal input split into the text and whether Enter follows it.
    public static func split(_ sequence: String) -> (body: String, submit: Bool) {
        if sequence.hasSuffix("\r") {
            return (String(sequence.dropLast()), true)
        }
        return (sequence, false)
    }

    /// What the terminal of `cli` gets for a lone `/name` (a command, a skill, or a path the agent
    /// does not list as one): the name, a space, Enter, so that its `/` list does not pick another
    /// entry (`DeckComposerCLI.closesCommandListWithSpace`). Nil for any other text, and for an
    /// agent whose list Enter leaves alone: sent as usual.
    public static func commandSequence(_ text: String, cli: DeckComposerCLI) -> String? {
        guard cli.closesCommandListWithSpace else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 1, trimmed.hasPrefix("/"),
              !trimmed.contains(where: { $0.isWhitespace || $0.isNewline }) else { return nil }
        return trimmed + " \r"
    }

    /// The question of `/btw <question>`, nil for any other text. The agents answer
    /// it at once, beside a running turn and without joining its conversation, so Deck sends it
    /// at once too: never held behind a model switch or the turn, never shown as a queued prompt.
    public static func sideQuestion(_ text: String, cli: DeckComposerCLI) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/btw"), let after = trimmed.dropFirst(4).first, after.isWhitespace || after.isNewline else { return nil }
        let question = trimmed.dropFirst(4).trimmingCharacters(in: .whitespacesAndNewlines)
        return question.isEmpty ? nil : question
    }

    // MARK: - The agent's own queue (Codex / TRAE)

    /// Where `queue` sends a message for a tab: the CLI the tab runs and the thread on screen.
    public struct QueueTarget: Equatable, Sendable {
        public var executable: String
        public var threadID: String
        /// The variables that name the TUI's folder, and its home, as it has them (nil: not set
        /// there); empty for Deck's own. The queue of another folder is another account's.
        public var folder: [String: String?] = [:]
    }

    /// `QueueTarget.folder` of the `agent` ("codex", "traex") with this process `environment`, else
    /// by the folder its thread was found open in (`dataDir`). Nil when neither can be read: the
    /// prompt is typed then.
    static func queueFolder(agent: String, environment: [String: String]?, dataDir: String?) -> [String: String?]? {
        let variables = agent == "traex" ? ["TRAECLI_HOME", "TRAE_HOME"] : ["CODEX_HOME"]
        if let environment {
            return Dictionary(uniqueKeysWithValues: (variables + ["HOME"]).map { ($0, environment[$0]) })
        }
        guard let dataDir, !dataDir.isEmpty else { return nil }
        return [variables[0]: dataDir]
    }

    /// Typed into the TUI, not queued: its own commands (`/model`), Codex's shell escape (`!ls`).
    public static func canQueue(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return !trimmed.hasPrefix("/") && !trimmed.hasPrefix("!")
    }

    /// The thread id of a Codex / TRAE rollout log (`rollout-<time>-<uuid>.jsonl`).
    public static func threadID(ofRollout path: String) -> String? {
        let name = (path as NSString).lastPathComponent
        guard name.hasPrefix("rollout-"), name.hasSuffix(".jsonl") else { return nil }
        let stem = String(name.dropLast(".jsonl".count))
        guard stem.count >= 36 else { return nil }
        let id = String(stem.suffix(36))
        return id.split(separator: "-").map(\.count) == [8, 4, 4, 4, 12] ? id.lowercased() : nil
    }

    /// The command that queues `text` for `target`. `--message=` keeps a text that starts with a
    /// dash from being read as an option.
    public static func queueArguments(target: QueueTarget, text: String) -> [String] {
        [target.executable, "queue", "--thread", target.threadID, "--message=\(text)"]
    }

    /// The Codex / TRAE CLI running in `block` and the thread its screen shows, or nil when
    /// either cannot be named for certain (no thread written yet, another agent, no process).
    static func queueTarget(block: DeckBlockSnapshot, homeDir: String = NSHomeDirectory()) -> QueueTarget? {
        guard block.exited == nil else { return nil }
        let agentPIDs = DeckLocalTrackAReader.codexProcessIDs(block: block)
        for pid in agentPIDs {
            let exe = deckProcessExecutablePath(pid: pid)
            let name = (exe as NSString).lastPathComponent.lowercased()
            let agent: String
            if name.contains("traex") || name.contains("trae") {
                agent = "traex"
            } else if name.contains("codex") {
                agent = "codex"
            } else {
                continue
            }
            // A TUI attached to another app-server (Deck's own, `--remote ws://…`) does not read
            // the local queue; Deck sends to those threads through that server.
            if DeckLocalTrackAReader.processArguments(pid: pid).contains("--remote") { return nil }
            // TRAE keeps its rollout open; Codex 0.174 does not, and its server log names it.
            func target(_ threadID: String, dataDir: String?) -> QueueTarget? {
                queueFolder(agent: agent, environment: DeckLocalTrackAReader.processEnvironment(pid: pid), dataDir: dataDir)
                    .map { QueueTarget(executable: exe, threadID: threadID, folder: $0) }
            }
            if let hint = DeckLocalTrackAReader.locateAgentSessionHint(block: block),
               hint.agent == agent, !hint.sessionID.isEmpty {
                return target(hint.sessionID, dataDir: hint.dataDir)
            }
            if case .rollout(let url) = DeckLocalTrackAReader.codexConversation(block: block, agent: agent, homeDir: homeDir),
               let id = threadID(ofRollout: url.path) {
                return target(id, dataDir: nil)
            }
            return nil
        }
        return nil
    }

    public enum QueueFailure: LocalizedError {
        case failed(String)
        public var errorDescription: String? {
            switch self {
            case .failed(let message): return message
            }
        }
    }

    /// Runs `queue`, with the environment Deck has and the TUI's own folder.
    static func runQueue(target: QueueTarget, text: String, timeout: TimeInterval = 10) throws {
        let process = Process()
        let args = queueArguments(target: target, text: text)
        process.executableURL = URL(fileURLWithPath: args[0])
        process.arguments = Array(args.dropFirst())
        var environment = ProcessInfo.processInfo.environment
        for (name, value) in target.folder { environment[name] = value }
        process.environment = environment
        let out = Pipe()
        process.standardOutput = out
        process.standardError = out
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning, Date() < deadline { usleep(20_000) }
        if process.isRunning {
            process.terminate()
            throw QueueFailure.failed("queue timed out")
        }
        let output = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        guard process.terminationStatus == 0, output.contains("Queued message") else {
            throw QueueFailure.failed(output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
}
