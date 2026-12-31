import AppKit
import Foundation
import FugueCodingAgents
import os
import SwiftUI

// MARK: - Multi-Agent Relay Models & Preferences

enum AgentRelayHarness: String, CaseIterable, Codable, Identifiable {
    case claude
    case codex
    case traex
    case antigravity
    case cursor

    var id: String { rawValue }

    var label: String { agent.label }

    var executable: String { agent.integration.executables[0] }

    var symbol: String { agent.descriptor.relaySymbol }

    static func parse(_ raw: String) -> AgentRelayHarness? {
        CodingAgent.parse(raw).map(AgentRelayHarness.init(agent:))
    }

    /// The agent this harness hands off to. Raw values are persisted, so they stay as they are.
    var agent: CodingAgent {
        switch self {
        case .claude: return .claude
        case .codex: return .codex
        case .traex: return .traex
        case .antigravity: return .agy
        case .cursor: return .cursor
        }
    }

    init(agent: CodingAgent) {
        self = Self.allCases.first { $0.agent == agent } ?? .claude
    }

    static func detect(from pane: TerminalPane) -> AgentRelayHarness? {
        // The running program is authoritative; titles and labels below only fill in when it is a shell.
        if let agent = CodingAgent.detect(programName: pane.programName) { return AgentRelayHarness(agent: agent) }
        let candidates = [pane.title, pane.reportedTitle, pane.label ?? ""]
        for text in candidates {
            let lower = text.lowercased()
            guard !lower.isEmpty else { continue }
            for harness in Self.allCases {
                if harness == .traex {
                    if lower == "traex"
                        || lower.hasPrefix("traex ")
                        || lower.hasPrefix("traex ·")
                        || lower.contains("/traex")
                        || lower == "trae"
                        || lower.hasPrefix("trae ")
                        || lower.hasPrefix("trae ·")
                        || lower.contains("/trae")
                        || lower.contains("trae-cli")
                        || lower.contains("trae-agent")
                        || lower.contains("trae cli") {
                        return .traex
                    }
                    continue
                }
                let exec = harness.executable.lowercased()
                if lower == harness.rawValue
                    || lower.hasPrefix(harness.rawValue + " ")
                    || lower.hasPrefix(harness.rawValue + " ·")
                    || lower.contains("/" + harness.rawValue)
                    || lower == exec
                    || lower.hasPrefix(exec + " ")
                    || lower.contains("/" + exec)
                    || lower.contains(harness.label.lowercased()) {
                    return harness
                }
            }
        }
        return nil
    }

    /// Suggests the natural next relay partner when handing off from a source pane.
    static func suggestedTarget(for sourcePane: TerminalPane, preferred: AgentRelayHarness) -> AgentRelayHarness {
        guard let current = detect(from: sourcePane) else { return preferred }
        if current != preferred { return preferred }
        return current == .claude ? .codex : .claude
    }
}

enum AgentRelayRolePreset: String, CaseIterable, Codable, Identifiable {
    case continueTask
    case implementPlan
    case reviewAndTest
    case debugFailure

    var id: String { rawValue }

    var label: String {
        switch self {
        case .continueTask: return "Continue Task"
        case .implementPlan: return "Implement Plan"
        case .reviewAndTest: return "Review & Verify"
        case .debugFailure: return "Diagnose & Fix"
        }
    }

    var badge: String {
        switch self {
        case .continueTask: return "Relay · Continue"
        case .implementPlan: return "Plan → Code"
        case .reviewAndTest: return "Code → Review"
        case .debugFailure: return "Debug → Fix"
        }
    }

    var symbol: String {
        switch self {
        case .continueTask: return "arrow.triangle.branch"
        case .implementPlan: return "hammer"
        case .reviewAndTest: return "checkmark.shield"
        case .debugFailure: return "stethoscope"
        }
    }

    var promptDirective: String {
        switch self {
        case .continueTask:
            return "Continue the task from the handoff context. Review what the previous agent completed and carry the remaining work to completion."
        case .implementPlan:
            return "Implement the architecture/plan produced by the previous agent. Write clean, production-ready code and run targeted verification."
        case .reviewAndTest:
            return "Review the previous agent's changes and findings for correctness, edge cases, and regressions, then run targeted tests."
        case .debugFailure:
            return "Diagnose the error or blocker captured in the handoff context and terminal viewport, identify the root cause, and apply a minimal fix."
        }
    }
}

enum AgentRelayDisposition: String, CaseIterable, Codable, Identifiable {
    case splitRight
    case newTab
    case siblingPane

    var id: String { rawValue }

    var label: String {
        switch self {
        case .splitRight: return "Split Right"
        case .newTab: return "New Tab"
        case .siblingPane: return "Sibling Pane"
        }
    }

    var symbol: String {
        switch self {
        case .splitRight: return "rectangle.split.2x1"
        case .newTab: return "plus.square.on.square"
        case .siblingPane: return "arrow.left.arrow.right.square"
        }
    }
}

struct AgentRelayPreferences: Codable, Equatable {
    static let currentFormat = "fugue-agent-relay-v1"
    static let defaultsKey = "agentRelayPreferences"
    static let didChange = Notification.Name("FugueAgentRelayPreferencesDidChange")

    var format: String = Self.currentFormat
    var defaultTarget: AgentRelayHarness = .codex
    var defaultDisposition: AgentRelayDisposition = .splitRight
    var defaultRole: AgentRelayRolePreset = .continueTask
    var includeGitContext: Bool = true
    var includeViewport: Bool = true
    var autoSyncFeishuOnRelay: Bool = true

    static let standard = AgentRelayPreferences()

    /// As synthesized, but a target Fugue no longer relays to (OpenCode, Pi) reads as the default
    /// one instead of losing the other settings.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        format = try container.decode(String.self, forKey: .format)
        let target = try container.decode(String.self, forKey: .defaultTarget)
        defaultTarget = AgentRelayHarness(rawValue: target) ?? .codex
        defaultDisposition = try container.decode(AgentRelayDisposition.self, forKey: .defaultDisposition)
        defaultRole = try container.decode(AgentRelayRolePreset.self, forKey: .defaultRole)
        includeGitContext = try container.decode(Bool.self, forKey: .includeGitContext)
        includeViewport = try container.decode(Bool.self, forKey: .includeViewport)
        autoSyncFeishuOnRelay = try container.decode(Bool.self, forKey: .autoSyncFeishuOnRelay)
    }

    init(
        format: String = Self.currentFormat,
        defaultTarget: AgentRelayHarness = .codex,
        defaultDisposition: AgentRelayDisposition = .splitRight,
        defaultRole: AgentRelayRolePreset = .continueTask,
        includeGitContext: Bool = true,
        includeViewport: Bool = true,
        autoSyncFeishuOnRelay: Bool = true
    ) {
        self.format = format
        self.defaultTarget = defaultTarget
        self.defaultDisposition = defaultDisposition
        self.defaultRole = defaultRole
        self.includeGitContext = includeGitContext
        self.includeViewport = includeViewport
        self.autoSyncFeishuOnRelay = autoSyncFeishuOnRelay
    }

    static func load(_ defaults: UserDefaults = .standard) -> AgentRelayPreferences {
        guard let data = defaults.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(AgentRelayPreferences.self, from: data),
              decoded.format == currentFormat else {
            return .standard
        }
        return decoded
    }

    func save(_ defaults: UserDefaults = .standard) {
        guard format == Self.currentFormat,
              let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
        NotificationCenter.default.post(name: Self.didChange, object: defaults)
    }
}

// MARK: - Git Context & Handoff Packet Builder

struct AgentRelayGitContext: Codable, Equatable {
    var branch: String
    var statusShort: String
    var diffStat: String

    var isEmpty: Bool {
        branch.isEmpty && statusShort.isEmpty && diffStat.isEmpty
    }

    static func capture(in directory: String) -> AgentRelayGitContext? {
        var isDir: ObjCBool = false
        guard !directory.isEmpty,
              FileManager.default.fileExists(atPath: directory, isDirectory: &isDir),
              isDir.boolValue else { return nil }

        // Run the three read-only git queries concurrently (`GIT_OPTIONAL_LOCKS=0` prevents
        // index-lock contention), cutting worst-case timeout wall time from 1.5s to 0.5s.
        let group = DispatchGroup()
        let outputs = OSAllocatedUnfairLock(initialState: (status: "", diff: ""))
        var branchOut: String?

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { group.leave() }
            let out = runGit(["status", "--short"], in: directory) ?? ""
            outputs.withLock { $0.status = out }
        }

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { group.leave() }
            let out = runGit(["diff", "--stat"], in: directory) ?? ""
            outputs.withLock { $0.diff = out }
        }

        branchOut = runGit(["rev-parse", "--abbrev-ref", "HEAD"], in: directory)
        group.wait()

        guard let branch = branchOut, !branch.isEmpty else {
            return nil
        }

        let (statusOut, diffOut) = outputs.withLock { ($0.status, $0.diff) }

        let cappedStatus = statusOut
            .components(separatedBy: .newlines)
            .prefix(25)
            .joined(separator: "\n")
        let cappedDiff = diffOut
            .components(separatedBy: .newlines)
            .prefix(20)
            .joined(separator: "\n")

        return AgentRelayGitContext(
            branch: branch.trimmingCharacters(in: .whitespacesAndNewlines),
            statusShort: cappedStatus.trimmingCharacters(in: .whitespacesAndNewlines),
            diffStat: cappedDiff.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    private static func runGit(_ arguments: [String], in directory: String, timeout: TimeInterval = 0.5) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        var env = ProcessInfo.processInfo.environment
        env["GIT_OPTIONAL_LOCKS"] = "0"
        process.environment = env

        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        let stdoutHandle = stdout.fileHandleForReading
        let stderrHandle = stderr.fileHandleForReading
        let collected = OSAllocatedUnfairLock(initialState: Data())
        let maxCaptureBytes = 65_536

        let ioGroup = DispatchGroup()
        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { ioGroup.leave() }
            while true {
                let chunk = stdoutHandle.availableData
                if chunk.isEmpty { break }
                collected.withLock { data in
                    let remaining = maxCaptureBytes - data.count
                    if remaining > 0 {
                        data.append(chunk.prefix(remaining))
                    }
                }
            }
        }
        ioGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            defer { ioGroup.leave() }
            while !stderrHandle.availableData.isEmpty {}
        }

        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }

        do {
            try process.run()
        } catch {
            try? stdoutHandle.close()
            try? stderrHandle.close()
            return nil
        }

        if done.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            try? stdoutHandle.close()
            try? stderrHandle.close()
            _ = ioGroup.wait(timeout: .now() + 0.05)
            return nil
        }

        _ = ioGroup.wait(timeout: .now() + 0.1)
        guard process.terminationStatus == 0 else { return nil }
        let snapshot = collected.withLock { $0 }
        return String(data: snapshot, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct AgentRelayPacket: Codable, Equatable, Identifiable {
    var id: UUID = UUID()
    var createdAt: Date = Date()
    var workspaceName: String
    var sourcePaneID: UUID
    var sourceBlockID: String
    var sourceTitle: String
    var sourceProgram: String
    var cwd: String
    var targetHarness: AgentRelayHarness
    var disposition: AgentRelayDisposition
    var role: AgentRelayRolePreset
    var customInstruction: String
    var conversation: AgentRelayConversation?
    var trackB: FeishuTrackBViewport?
    var gitContext: AgentRelayGitContext?
    var savedFilePath: String?
    var savedArchiveRelativePath: String? = nil

    var archiveFileName: String {
        let stamp = Int(createdAt.timeIntervalSince1970)
        return "handoff-\(stamp)-\(id.uuidString.prefix(6).lowercased()).md"
    }

    var preferredRelativePacketPath: String? {
        savedArchiveRelativePath ?? (savedFilePath != nil ? ".fugue/relay/latest.md" : nil)
    }

    var sourceAgentLabel: String {
        if let harness = AgentRelayHarness.parse(sourceProgram) ?? AgentRelayHarness.parse(sourceTitle) {
            return harness.label
        }
        return sourceProgram.isEmpty ? sourceTitle : sourceProgram
    }

    func renderMarkdown() -> String {
        let formatter = ISO8601DateFormatter()
        let timestamp = formatter.string(from: createdAt)
        var lines: [String] = []

        lines.append("# Fugue Multi-Agent Relay Packet")
        lines.append("")
        lines.append("- **Session**: `\(workspaceName)`")
        lines.append("- **From Agent / Pane**: \(sourceAgentLabel) (`\(sourceBlockID)`)")
        lines.append("- **To Agent**: \(targetHarness.label)")
        lines.append("- **Relay Mode**: \(role.label) (`\(role.badge)`) · \(disposition.label)")
        lines.append("- **Working Directory**: `\(cwd)`")
        lines.append("- **Created At**: `\(timestamp)`")
        lines.append("")
        lines.append("## 1. Handoff Objective")
        lines.append("")
        lines.append(role.promptDirective)
        let trimmedNote = customInstruction.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedNote.isEmpty {
            lines.append("")
            lines.append("### User Relay Instruction")
            lines.append(trimmedNote)
        }

        if let conversation, !conversation.isEmpty {
            lines.append("")
            lines.append("## 2. Structured Agent Transcript (Track A — \(sourceAgentLabel))")
            if let prompt = conversation.prompt, !prompt.isEmpty {
                lines.append("")
                lines.append("### Original User Request")
                lines.append(prompt)
            }
            if let reply = conversation.reply, !reply.isEmpty {
                lines.append("")
                lines.append("### Previous Agent Output / Plan / Findings")
                lines.append(reply)
            }
            if !conversation.recentTools.isEmpty {
                lines.append("")
                lines.append("### Recent Tool Trajectory")
                for tool in conversation.recentTools {
                    lines.append("- `\(tool.name)`: \(tool.detail)")
                }
            }
        }

        if let gitContext, !gitContext.isEmpty {
            lines.append("")
            lines.append("## 3. Git Workspace State")
            if !gitContext.branch.isEmpty {
                lines.append("- **Branch**: `\(gitContext.branch)`")
            }
            if !gitContext.statusShort.isEmpty {
                lines.append("")
                lines.append("### `git status --short`")
                lines.append("```text")
                lines.append(gitContext.statusShort)
                lines.append("```")
            }
            if !gitContext.diffStat.isEmpty {
                lines.append("")
                lines.append("### `git diff --stat`")
                lines.append("```text")
                lines.append(gitContext.diffStat)
                lines.append("```")
            }
        }

        if let trackB, !trackB.isEmpty {
            lines.append("")
            lines.append("## 4. Terminal Viewport Snapshot (Track B)")
            if let hint = trackB.interactivePromptHint, !hint.isEmpty {
                lines.append("- **Active Prompt / Blocker**: \(hint)")
            }
            lines.append("```text")
            lines.append(trackB.viewportTail)
            lines.append("```")
        }

        lines.append("")
        return lines.joined(separator: "\n")
    }

    @discardableResult
    func writeToWorkspaceDirectory() throws -> URL {
        let baseURL = URL(fileURLWithPath: cwd.isEmpty ? "/tmp" : cwd, isDirectory: true)
        let fugueDir = baseURL.appendingPathComponent(".fugue", isDirectory: true)
        let relayDir = fugueDir.appendingPathComponent("relay", isDirectory: true)
        try FileManager.default.createDirectory(at: relayDir, withIntermediateDirectories: true)

        // Ensure `.fugue/.gitignore` exists so relay packets never pollute `git status` in user repos
        let gitignoreURL = fugueDir.appendingPathComponent(".gitignore")
        if !FileManager.default.fileExists(atPath: gitignoreURL.path) {
            try? "*\n".write(to: gitignoreURL, atomically: true, encoding: .utf8)
        }

        let markdown = renderMarkdown()
        let latestURL = relayDir.appendingPathComponent("latest.md")
        try markdown.write(to: latestURL, atomically: true, encoding: .utf8)

        let archiveURL = relayDir.appendingPathComponent(archiveFileName)
        try markdown.write(to: archiveURL, atomically: true, encoding: .utf8)

        return latestURL
    }

    func buildKickoffPrompt(relativeFilePath: String? = ".fugue/relay/latest.md") -> String {
        let trimmedNote = customInstruction.trimmingCharacters(in: .whitespacesAndNewlines)
        var parts: [String] = []
        parts.append("[Fugue Agent Relay from \(sourceAgentLabel) (\(sourceBlockID)) · \(role.badge)]")
        if let relativeFilePath, !relativeFilePath.isEmpty {
            parts.append("Read `\(relativeFilePath)` first for the full handoff packet (original user request, previous agent output, tool trajectory, git status, and terminal viewport).")
        } else if let summary = conversation?.reply ?? trackB?.viewportTail, !summary.isEmpty {
            let inline = FeishuTranscriptExtractor.truncateInline(summary, maxLength: 320)
            parts.append("Prior context: \(inline)")
        }
        parts.append(role.promptDirective)
        if !trimmedNote.isEmpty {
            parts.append("Handoff instruction: \(trimmedNote)")
        }
        return parts.joined(separator: " ")
    }

    func buildShellLaunchCommand(relativeFilePath: String? = ".fugue/relay/latest.md") -> String {
        let prompt = buildKickoffPrompt(relativeFilePath: relativeFilePath)
        return targetHarness.agent.buildLaunchCommandLine(initialPrompt: prompt)
    }
}

struct AgentRelayRecord: Codable, Equatable, Identifiable {
    var id: UUID = UUID()
    var timestamp: Date = Date()
    var sourcePaneID: UUID
    var targetPaneID: UUID
    var sourceAgentLabel: String
    var targetHarness: AgentRelayHarness
    var role: AgentRelayRolePreset
    var disposition: AgentRelayDisposition
    var customInstruction: String
    var packetPath: String?
}

struct AgentRelaySourceSnapshot: Sendable {
    var workspaceName: String
    var sourcePaneID: UUID
    var sourceBlockID: String
    var sourceTitle: String
    var sourceProgram: String
    var cwd: String
    /// Where the pane's server reads its conversation; nil for a pane without a server.
    var server: FugueServerClient?
    var serverBlockID: String?
    var rawViewportCapture: String?
    var preferences: AgentRelayPreferences

    /// The pane's folder is on another machine: nothing here is read from it or written to it.
    var isRemote: Bool { server?.remoteHostID != nil }
}

struct AgentRelayCapturedContext: Sendable {
    var conversation: AgentRelayConversation?
    var trackB: FeishuTrackBViewport?
    var gitContext: AgentRelayGitContext?
}

enum AgentRelayBuilder {
    /// Internal test hook to observe or intercept off-main context capture deterministically.
    internal final class CaptureHookBox: @unchecked Sendable {
        private let handler = OSAllocatedUnfairLock<(@Sendable (AgentRelaySourceSnapshot) -> AgentRelayCapturedContext)?>(initialState: nil)

        func get() -> (@Sendable (AgentRelaySourceSnapshot) -> AgentRelayCapturedContext)? {
            handler.withLock { $0 }
        }

        func set(_ newValue: (@Sendable (AgentRelaySourceSnapshot) -> AgentRelayCapturedContext)?) {
            handler.withLock { $0 = newValue }
        }
    }

    internal static let testCaptureContextHook = CaptureHookBox()

    /// Fast (<0.5 ms) main-thread snapshot of pane/model state needed to assemble a relay packet off-main.
    @MainActor
    static func captureSourceSnapshot(
        from pane: TerminalPane,
        in model: WorkspaceModel,
        preferences: AgentRelayPreferences? = nil,
        viewportOverride: String? = nil
    ) -> AgentRelaySourceSnapshot {
        let prefs = preferences ?? model.agentRelayPreferences
        let effectiveCWD = pane.currentDirectory()
        let program = pane.programName.isEmpty ? pane.title : pane.programName
        let rawCapture: String? = prefs.includeViewport
            ? (viewportOverride ?? pane.captureTail(maxRows: 64))
            : nil
        return AgentRelaySourceSnapshot(
            workspaceName: model.workspaceName,
            sourcePaneID: pane.id,
            sourceBlockID: "block:" + pane.id.uuidString.lowercased(),
            sourceTitle: pane.displayTitle,
            sourceProgram: program,
            cwd: effectiveCWD,
            server: pane.serverClient,
            serverBlockID: pane.serverBlockID,
            rawViewportCapture: rawCapture,
            preferences: prefs
        )
    }

    /// Off-main capture of the agent's conversation, Track B viewport, and parallelized git workspace state.
    nonisolated static func captureContext(from snapshot: AgentRelaySourceSnapshot) -> AgentRelayCapturedContext {
        if let hook = testCaptureContextHook.get() {
            return hook(snapshot)
        }
        let conversation = snapshot.server.flatMap { server in
            snapshot.serverBlockID.flatMap { ServedConversation.read(blockID: $0, from: server) }
        }.map(AgentRelayConversation.init)

        let trackB: FeishuTrackBViewport? = snapshot.preferences.includeViewport
            ? snapshot.rawViewportCapture.flatMap { FeishuViewportExtractor.extract(from: $0, maxLines: 22) }
            : nil

        let gitContext: AgentRelayGitContext? = snapshot.preferences.includeGitContext && !snapshot.isRemote
            ? AgentRelayGitContext.capture(in: snapshot.cwd)
            : nil

        return AgentRelayCapturedContext(
            conversation: conversation,
            trackB: trackB,
            gitContext: gitContext
        )
    }

    /// Off-main packet assembly and `.fugue/relay/` file write from a captured source snapshot.
    nonisolated static func assemblePacket(
        from snapshot: AgentRelaySourceSnapshot,
        target: AgentRelayHarness,
        disposition: AgentRelayDisposition,
        role: AgentRelayRolePreset,
        customInstruction: String = "",
        precomputedContext: AgentRelayCapturedContext? = nil
    ) -> AgentRelayPacket {
        let context = precomputedContext ?? captureContext(from: snapshot)
        var packet = AgentRelayPacket(
            workspaceName: snapshot.workspaceName,
            sourcePaneID: snapshot.sourcePaneID,
            sourceBlockID: snapshot.sourceBlockID,
            sourceTitle: snapshot.sourceTitle,
            sourceProgram: snapshot.sourceProgram,
            cwd: snapshot.cwd,
            targetHarness: target,
            disposition: disposition,
            role: role,
            customInstruction: customInstruction,
            conversation: context.conversation,
            trackB: context.trackB,
            gitContext: context.gitContext,
            savedFilePath: nil
        )

        if !snapshot.isRemote, let url = try? packet.writeToWorkspaceDirectory() {
            packet.savedFilePath = url.path
            packet.savedArchiveRelativePath = ".fugue/relay/\(packet.archiveFileName)"
        }
        return packet
    }

    @MainActor
    static func buildPacket(
        from pane: TerminalPane,
        in model: WorkspaceModel,
        target: AgentRelayHarness,
        disposition: AgentRelayDisposition,
        role: AgentRelayRolePreset,
        customInstruction: String = "",
        preferences: AgentRelayPreferences? = nil,
        viewportOverride: String? = nil
    ) -> AgentRelayPacket {
        let snapshot = captureSourceSnapshot(
            from: pane,
            in: model,
            preferences: preferences,
            viewportOverride: viewportOverride
        )
        return assemblePacket(
            from: snapshot,
            target: target,
            disposition: disposition,
            role: role,
            customInstruction: customInstruction
        )
    }

    @MainActor
    static func buildPacketAsync(
        from pane: TerminalPane,
        in model: WorkspaceModel,
        target: AgentRelayHarness,
        disposition: AgentRelayDisposition,
        role: AgentRelayRolePreset,
        customInstruction: String = "",
        preferences: AgentRelayPreferences? = nil,
        viewportOverride: String? = nil
    ) async -> AgentRelayPacket {
        let snapshot = captureSourceSnapshot(
            from: pane,
            in: model,
            preferences: preferences,
            viewportOverride: viewportOverride
        )
        return await Task.detached(priority: .userInitiated) {
            assemblePacket(
                from: snapshot,
                target: target,
                disposition: disposition,
                role: role,
                customInstruction: customInstruction
            )
        }.value
    }
}

// MARK: - WorkspaceModel Multi-Agent Relay Operations

extension WorkspaceModel {
    /// Opens the Command Palette directly on the Multi-Agent Relay subpage for the specified (or focused) pane.
    func openAgentRelayPalette(for paneID: UUID? = nil) {
        guard !isClosed, !settingsBlocksInput, window?.attachedSheet == nil, NSApp.modalWindow == nil,
              let pane = paneID.flatMap({ panes[$0] }) ?? focusedPane else { return }
        if showSettings { showSettings = false }
        if paletteSubpage == .agentRelay(pane.id) { return }
        window?.makeKeyAndOrderFront(nil)
        openPaletteSubpage(.agentRelay(pane.id))
    }

    /// Returns sibling panes in the same tab as `sourcePaneID`, ordered by recent focus.
    func siblingPanes(for sourcePaneID: UUID) -> [TerminalPane] {
        guard let tab = tabs.first(where: { $0.paneIDs.contains(sourcePaneID) }) else { return [] }
        let orderedIDs = (tab.recentPaneFocus + tab.paneIDs).filter { $0 != sourcePaneID }
        var seen = Set<UUID>()
        return orderedIDs.filter { seen.insert($0).inserted }.compactMap { id in
            guard let pane = panes[id], !pane.isClosed else { return nil }
            return pane
        }
    }

    /// Async variant of `copyAgentRelayPacket`: builds and writes the handoff packet off-main, then copies to the clipboard.
    @MainActor
    @discardableResult
    func copyAgentRelayPacketAsync(
        from sourcePaneID: UUID? = nil,
        target: AgentRelayHarness? = nil,
        role: AgentRelayRolePreset? = nil,
        customInstruction: String = ""
    ) async -> AgentRelayPacket? {
        guard !isClosed,
              let sourcePane = sourcePaneID.flatMap({ panes[$0] }) ?? focusedPane,
              !sourcePane.isClosed else { return nil }
        let prefs = agentRelayPreferences
        let resolvedTarget = target ?? AgentRelayHarness.suggestedTarget(for: sourcePane, preferred: prefs.defaultTarget)
        let resolvedRole = role ?? prefs.defaultRole
        if showPalette { showPalette = false }

        let packet = await AgentRelayBuilder.buildPacketAsync(
            from: sourcePane,
            in: self,
            target: resolvedTarget,
            disposition: prefs.defaultDisposition,
            role: resolvedRole,
            customInstruction: customInstruction,
            preferences: prefs
        )
        guard !isClosed, !sourcePane.isClosed, panes[sourcePane.id] === sourcePane else { return nil }

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(packet.renderMarkdown(), forType: .string)
        return packet
    }

    /// Executes a t3code-style multi-agent relay handoff from `sourcePaneID` to `target` in a split pane, new tab, or existing sibling pane.
    @MainActor
    @discardableResult
    func performAgentRelay(
        from sourcePaneID: UUID? = nil,
        to target: AgentRelayHarness? = nil,
        disposition: AgentRelayDisposition? = nil,
        role: AgentRelayRolePreset? = nil,
        customInstruction: String = "",
        targetSiblingPaneID: UUID? = nil
    ) -> (packet: AgentRelayPacket, targetPane: TerminalPane)? {
        guard !isClosed,
              let sourcePane = sourcePaneID.flatMap({ panes[$0] }) ?? focusedPane,
              !sourcePane.isClosed else { return nil }

        let prefs = agentRelayPreferences
        let resolvedTarget = target ?? AgentRelayHarness.suggestedTarget(for: sourcePane, preferred: prefs.defaultTarget)
        let resolvedDisposition = disposition ?? prefs.defaultDisposition
        let resolvedRole = role ?? prefs.defaultRole

        let packet = AgentRelayBuilder.buildPacket(
            from: sourcePane,
            in: self,
            target: resolvedTarget,
            disposition: resolvedDisposition,
            role: resolvedRole,
            customInstruction: customInstruction,
            preferences: prefs
        )

        return completeAgentRelay(
            packet: packet,
            sourcePane: sourcePane,
            target: resolvedTarget,
            disposition: resolvedDisposition,
            role: resolvedRole,
            customInstruction: customInstruction,
            targetSiblingPaneID: targetSiblingPaneID
        )
    }

    /// Async variant of `performAgentRelay`: builds the handoff packet off-main so UI interactions never stall on git/transcript I/O.
    @MainActor
    @discardableResult
    func performAgentRelayAsync(
        from sourcePaneID: UUID? = nil,
        to target: AgentRelayHarness? = nil,
        disposition: AgentRelayDisposition? = nil,
        role: AgentRelayRolePreset? = nil,
        customInstruction: String = "",
        targetSiblingPaneID: UUID? = nil
    ) async -> (packet: AgentRelayPacket, targetPane: TerminalPane)? {
        guard !isClosed,
              let sourcePane = sourcePaneID.flatMap({ panes[$0] }) ?? focusedPane,
              !sourcePane.isClosed else { return nil }

        let prefs = agentRelayPreferences
        let resolvedTarget = target ?? AgentRelayHarness.suggestedTarget(for: sourcePane, preferred: prefs.defaultTarget)
        let resolvedDisposition = disposition ?? prefs.defaultDisposition
        let resolvedRole = role ?? prefs.defaultRole
        if showPalette { showPalette = false }

        let packet = await AgentRelayBuilder.buildPacketAsync(
            from: sourcePane,
            in: self,
            target: resolvedTarget,
            disposition: resolvedDisposition,
            role: resolvedRole,
            customInstruction: customInstruction,
            preferences: prefs
        )
        guard !isClosed, !sourcePane.isClosed, panes[sourcePane.id] === sourcePane else { return nil }

        return completeAgentRelay(
            packet: packet,
            sourcePane: sourcePane,
            target: resolvedTarget,
            disposition: resolvedDisposition,
            role: resolvedRole,
            customInstruction: customInstruction,
            targetSiblingPaneID: targetSiblingPaneID
        )
    }

    @MainActor
    private func completeAgentRelay(
        packet: AgentRelayPacket,
        sourcePane: TerminalPane,
        target resolvedTarget: AgentRelayHarness,
        disposition resolvedDisposition: AgentRelayDisposition,
        role resolvedRole: AgentRelayRolePreset,
        customInstruction: String,
        targetSiblingPaneID: UUID?
    ) -> (packet: AgentRelayPacket, targetPane: TerminalPane)? {
        let relativeRef = packet.preferredRelativePacketPath
        let kickoffPrompt = packet.buildKickoffPrompt(relativeFilePath: relativeRef)
        let launchCommandLine = agentLaunchCommandLine(resolvedTarget.agent, prompt: kickoffPrompt)
        let paneBadgeLabel = "\(resolvedTarget.label) · \(resolvedRole.badge)"

        if showPalette { showPalette = false }

        let destinationPane: TerminalPane?
        var deliveredDirectlyToRunningAgent = false

        switch resolvedDisposition {
        case .siblingPane:
            let requestedSibling = targetSiblingPaneID.flatMap { panes[$0] }.flatMap { $0.isClosed ? nil : $0 }
            let sibling = requestedSibling ?? siblingPanes(for: sourcePane.id).first
            if let sibling {
                destinationPane = sibling
                deliveredDirectlyToRunningAgent = AgentRelayHarness.detect(from: sibling) != nil
                focus(sibling.id)
            } else if canSplit(.columns, pane: sourcePane.id) {
                destinationPane = split(.right, pane: sourcePane.id, cwd: sourcePane.currentDirectory(), focus: true)
            } else {
                destinationPane = newTab(cwd: sourcePane.currentDirectory(), label: paneBadgeLabel, focus: true)
            }

        case .splitRight:
            if canSplit(.columns, pane: sourcePane.id) {
                destinationPane = split(.right, pane: sourcePane.id, cwd: sourcePane.currentDirectory(), focus: true)
            } else if let bestFit = bestFitSplitDirection(pane: sourcePane.id) {
                destinationPane = split(bestFit, pane: sourcePane.id, cwd: sourcePane.currentDirectory(), focus: true)
            } else {
                destinationPane = newTab(cwd: sourcePane.currentDirectory(), label: paneBadgeLabel, focus: true)
            }

        case .newTab:
            destinationPane = newTab(cwd: sourcePane.currentDirectory(), label: paneBadgeLabel, focus: true)
        }

        guard let targetPane = destinationPane else { return nil }

        if !deliveredDirectlyToRunningAgent {
            _ = try? targetPane.setLabel(paneBadgeLabel)
        }

        let payloadToSend = deliveredDirectlyToRunningAgent ? kickoffPrompt : launchCommandLine
        deliverRelayInput(to: targetPane, text: payloadToSend)

        let record = AgentRelayRecord(
            sourcePaneID: sourcePane.id,
            targetPaneID: targetPane.id,
            sourceAgentLabel: packet.sourceAgentLabel,
            targetHarness: resolvedTarget,
            role: resolvedRole,
            disposition: resolvedDisposition,
            customInstruction: customInstruction,
            packetPath: relativeRef ?? packet.savedFilePath
        )
        recordAgentRelay(record)

        return (packet, targetPane)
    }

    /// Finds the most recent active relay partner for `paneID` (either the source pane that relayed into `paneID` or the target pane `paneID` relayed into).
    func relayPartnerPane(for paneID: UUID) -> (partner: TerminalPane, record: AgentRelayRecord, isReturnToSource: Bool)? {
        for record in agentRelayHistory {
            if record.targetPaneID == paneID, let source = panes[record.sourcePaneID], !source.isClosed {
                return (source, record, true)
            }
            if record.sourcePaneID == paneID, let target = panes[record.targetPaneID], !target.isClosed {
                return (target, record, false)
            }
        }
        return nil
    }

    /// Returns review findings or task output from `paneID` back to its relay partner pane in the same workspace.
    @MainActor
    @discardableResult
    func returnRelayFindingsToPartner(
        from paneID: UUID? = nil,
        customInstruction: String = ""
    ) -> (packet: AgentRelayPacket, targetPane: TerminalPane)? {
        guard !isClosed,
              let sourcePane = paneID.flatMap({ panes[$0] }) ?? focusedPane,
              !sourcePane.isClosed,
              let partnerInfo = relayPartnerPane(for: sourcePane.id) else {
            return nil
        }
        let targetHarness = AgentRelayHarness.detect(from: partnerInfo.partner)
            ?? AgentRelayHarness.parse(partnerInfo.record.sourceAgentLabel)
            ?? agentRelayPreferences.defaultTarget
        let defaultNote = customInstruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Apply the review findings and verification feedback from \(sourcePane.displayTitle)."
            : customInstruction
        let inSameTab = siblingPanes(for: sourcePane.id).contains { $0.id == partnerInfo.partner.id }

        if inSameTab {
            return performAgentRelay(
                from: sourcePane.id,
                to: targetHarness,
                disposition: .siblingPane,
                role: .continueTask,
                customInstruction: defaultNote,
                targetSiblingPaneID: partnerInfo.partner.id
            )
        } else {
            let packet = AgentRelayBuilder.buildPacket(
                from: sourcePane,
                in: self,
                target: targetHarness,
                disposition: .siblingPane,
                role: .continueTask,
                customInstruction: defaultNote,
                preferences: agentRelayPreferences
            )
            return completeReturnRelayToPartner(
                packet: packet,
                sourcePane: sourcePane,
                partner: partnerInfo.partner,
                targetHarness: targetHarness,
                customInstruction: defaultNote
            )
        }
    }

    /// Async variant of `returnRelayFindingsToPartner`: builds the handoff packet off-main before focusing and delivering to the partner pane.
    @MainActor
    @discardableResult
    func returnRelayFindingsToPartnerAsync(
        from paneID: UUID? = nil,
        customInstruction: String = ""
    ) async -> (packet: AgentRelayPacket, targetPane: TerminalPane)? {
        guard !isClosed,
              let sourcePane = paneID.flatMap({ panes[$0] }) ?? focusedPane,
              !sourcePane.isClosed,
              let partnerInfo = relayPartnerPane(for: sourcePane.id) else {
            return nil
        }
        let targetHarness = AgentRelayHarness.detect(from: partnerInfo.partner)
            ?? AgentRelayHarness.parse(partnerInfo.record.sourceAgentLabel)
            ?? agentRelayPreferences.defaultTarget
        let defaultNote = customInstruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Apply the review findings and verification feedback from \(sourcePane.displayTitle)."
            : customInstruction
        if showPalette { showPalette = false }

        let packet = await AgentRelayBuilder.buildPacketAsync(
            from: sourcePane,
            in: self,
            target: targetHarness,
            disposition: .siblingPane,
            role: .continueTask,
            customInstruction: defaultNote,
            preferences: agentRelayPreferences
        )
        guard !isClosed,
              !sourcePane.isClosed,
              panes[sourcePane.id] === sourcePane,
              let livePartner = panes[partnerInfo.partner.id],
              !livePartner.isClosed else {
            return nil
        }

        if siblingPanes(for: sourcePane.id).contains(where: { $0.id == livePartner.id }) {
            return completeAgentRelay(
                packet: packet,
                sourcePane: sourcePane,
                target: targetHarness,
                disposition: .siblingPane,
                role: .continueTask,
                customInstruction: defaultNote,
                targetSiblingPaneID: livePartner.id
            )
        } else {
            return completeReturnRelayToPartner(
                packet: packet,
                sourcePane: sourcePane,
                partner: livePartner,
                targetHarness: targetHarness,
                customInstruction: defaultNote
            )
        }
    }

    @MainActor
    private func completeReturnRelayToPartner(
        packet: AgentRelayPacket,
        sourcePane: TerminalPane,
        partner: TerminalPane,
        targetHarness: AgentRelayHarness,
        customInstruction: String
    ) -> (packet: AgentRelayPacket, targetPane: TerminalPane) {
        let relativeRef = packet.preferredRelativePacketPath
        let partnerHasRunningAgent = AgentRelayHarness.detect(from: partner) != nil
        let payloadToSend = partnerHasRunningAgent
            ? packet.buildKickoffPrompt(relativeFilePath: relativeRef)
            : agentLaunchCommandLine(targetHarness.agent, prompt: packet.buildKickoffPrompt(relativeFilePath: relativeRef))
        if showPalette { showPalette = false }
        selectNotificationPane(partner.id)
        deliverRelayInput(to: partner, text: payloadToSend)

        let record = AgentRelayRecord(
            sourcePaneID: sourcePane.id,
            targetPaneID: partner.id,
            sourceAgentLabel: packet.sourceAgentLabel,
            targetHarness: targetHarness,
            role: .continueTask,
            disposition: .siblingPane,
            customInstruction: customInstruction,
            packetPath: relativeRef ?? packet.savedFilePath
        )
        recordAgentRelay(record)
        return (packet, partner)
    }

    /// Launches a t3code-style side-by-side comparison by relaying the current context to two agents in split panes.
    @MainActor
    @discardableResult
    func performParallelAgentComparison(
        from sourcePaneID: UUID? = nil,
        primary: AgentRelayHarness = .claude,
        secondary: AgentRelayHarness = .codex,
        role: AgentRelayRolePreset? = nil,
        customInstruction: String = ""
    ) -> (first: (packet: AgentRelayPacket, targetPane: TerminalPane), second: (packet: AgentRelayPacket, targetPane: TerminalPane))? {
        guard !isClosed,
              let sourcePane = sourcePaneID.flatMap({ panes[$0] }) ?? focusedPane,
              !sourcePane.isClosed else { return nil }
        let currentHarness = AgentRelayHarness.detect(from: sourcePane)
        let firstTarget = (currentHarness == primary) ? secondary : primary
        let secondTarget: AgentRelayHarness = (firstTarget == .claude) ? .codex : .claude

        guard let firstOutcome = performAgentRelay(
            from: sourcePane.id,
            to: firstTarget,
            disposition: .splitRight,
            role: role,
            customInstruction: customInstruction
        ) else { return nil }

        let canSplitAgain = canSplit(.columns, pane: sourcePane.id) || bestFitSplitDirection(pane: sourcePane.id) != nil
        let secondDisposition: AgentRelayDisposition = canSplitAgain ? .splitRight : .newTab
        guard let secondOutcome = performAgentRelay(
            from: sourcePane.id,
            to: secondTarget,
            disposition: secondDisposition,
            role: role,
            customInstruction: customInstruction
        ) else { return nil }

        return (firstOutcome, secondOutcome)
    }

    /// Async variant of `performParallelAgentComparison`: captures git/Track-A/Track-B context ONCE off-main
    /// and reuses it across both target panes while writing distinct immutable archive files.
    @MainActor
    @discardableResult
    func performParallelAgentComparisonAsync(
        from sourcePaneID: UUID? = nil,
        primary: AgentRelayHarness = .claude,
        secondary: AgentRelayHarness = .codex,
        role: AgentRelayRolePreset? = nil,
        customInstruction: String = ""
    ) async -> (first: (packet: AgentRelayPacket, targetPane: TerminalPane), second: (packet: AgentRelayPacket, targetPane: TerminalPane))? {
        guard !isClosed,
              let sourcePane = sourcePaneID.flatMap({ panes[$0] }) ?? focusedPane,
              !sourcePane.isClosed else { return nil }
        let prefs = agentRelayPreferences
        let resolvedRole = role ?? prefs.defaultRole
        let currentHarness = AgentRelayHarness.detect(from: sourcePane)
        let firstTarget = (currentHarness == primary) ? secondary : primary
        let secondTarget: AgentRelayHarness = (firstTarget == .claude) ? .codex : .claude
        if showPalette { showPalette = false }

        let snapshot = AgentRelayBuilder.captureSourceSnapshot(
            from: sourcePane,
            in: self,
            preferences: prefs
        )

        let (sharedContext, firstPacket) = await Task.detached(priority: .userInitiated) {
            let captured = AgentRelayBuilder.captureContext(from: snapshot)
            let packet = AgentRelayBuilder.assemblePacket(
                from: snapshot,
                target: firstTarget,
                disposition: .splitRight,
                role: resolvedRole,
                customInstruction: customInstruction,
                precomputedContext: captured
            )
            return (captured, packet)
        }.value

        guard !isClosed, !sourcePane.isClosed, panes[sourcePane.id] === sourcePane else { return nil }
        guard let firstOutcome = completeAgentRelay(
            packet: firstPacket,
            sourcePane: sourcePane,
            target: firstTarget,
            disposition: .splitRight,
            role: resolvedRole,
            customInstruction: customInstruction,
            targetSiblingPaneID: nil
        ) else { return nil }

        let canSplitAgain = canSplit(.columns, pane: sourcePane.id) || bestFitSplitDirection(pane: sourcePane.id) != nil
        let secondDisposition: AgentRelayDisposition = canSplitAgain ? .splitRight : .newTab

        let secondPacket = await Task.detached(priority: .userInitiated) {
            AgentRelayBuilder.assemblePacket(
                from: snapshot,
                target: secondTarget,
                disposition: secondDisposition,
                role: resolvedRole,
                customInstruction: customInstruction,
                precomputedContext: sharedContext
            )
        }.value

        guard !isClosed, !sourcePane.isClosed, panes[sourcePane.id] === sourcePane else { return nil }
        guard let secondOutcome = completeAgentRelay(
            packet: secondPacket,
            sourcePane: sourcePane,
            target: secondTarget,
            disposition: secondDisposition,
            role: resolvedRole,
            customInstruction: customInstruction,
            targetSiblingPaneID: nil
        ) else { return nil }

        return (firstOutcome, secondOutcome)
    }

    private func deliverRelayInput(to pane: TerminalPane, text: String) {
        guard !pane.isClosed, !text.isEmpty else { return }
        let encoded = TerminalInputController.encodedDeliveryBytes(for: text, engine: pane.engine)
        // Its server pastes it and presses Enter once the terminal shows it, when it can; else
        // Enter follows the paste after a pause.
        if pane.submitThroughServer(encoded) { return }
        pane.send(Data(encoded))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak pane] in
            guard let pane, !pane.isClosed else { return }
            if let enter = TerminalKeyBinding.parse("enter") {
                _ = pane.sendKey(enter)
            } else {
                pane.send(Data("\r".utf8))
            }
        }
    }
}
