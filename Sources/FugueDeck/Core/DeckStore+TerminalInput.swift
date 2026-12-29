import Foundation

/// A terminal tab's input as Deck reaches it: the agent's input box as its screen shows it, and
/// a way to write to the terminal.
struct DeckTerminalInputPort: Sendable {
    let readBox: @Sendable () async -> DeckTerminalInputBox?
    let write: @Sendable (String) async throws -> Void
    /// Claude Code's `/btw` panel, when the screen shows it instead of the input box.
    var readSidePanel: @Sendable () async -> DeckClaudeSidePanel? = { nil }
    /// Claude Code's side chat, when its pane shows beside the conversation.
    var readSideChat: @Sendable () async -> DeckClaudeSideChatPane? = { nil }
    /// A named key (`down`), sent the way the terminal's mode wants it.
    var pressKey: @Sendable (String) async throws -> Void = { _ in }
    /// The input box also while Claude Code shows an entry of its prompt history in it
    /// (`DeckTerminalInputBox.recalledHistory`), which `readBox` does not read: pulling queued
    /// prompts back with ↑ tells the two apart (`DeckStore+PromptEdit`).
    var readBoxShowingHistory: @Sendable () async -> DeckTerminalInputBox? = { nil }
    /// The screen as plain text: what the agent shows around its input box (Claude Code's
    /// "Press up to edit queued messages", Cursor CLI's follow-ups), read before Deck sends a
    /// queued prompt now (`DeckStore+QueuedSendNow`).
    var readScreen: @Sendable () async -> String? = { nil }
    /// The server types a command or prompt and presses Enter once it shows
    /// (`block.submit_prompt`); nil on an older server.
    var submit: (@Sendable (String) async throws -> Void)? = nil

    /// `text` typed, then one Enter (`DeckPromptDelivery.typeAndSubmit`): Codex / TRAE read an
    /// Enter that comes with the text as part of a paste.
    func typeAndSubmit(_ text: String) async throws {
        let write = self.write
        try await DeckPromptDelivery.typeAndSubmit(text, serverSubmit: submit, write: write, enter: { try await write("\r") })
    }
}

/// Deck keeps off a tab's terminal until `until`: it is driving the terminal itself (a send, a
/// model switch), and a read or a key of its own in between would land in the wrong place.
struct DeckTerminalInputPause {
    let threadKey: String
    var until: Date
}

/// The input box of a Claude Code, Codex or Cursor CLI terminal tab on this Mac, as Deck uses
/// it: emptied before Deck sends a prompt (text typed in the terminal would end up in front of
/// it), read to see a typed `/model` or `/effort` taken, and watched for Claude Code's `/btw`
/// panel, which holds its place.
///
/// Deck's composer and the terminal's input box are not kept the same: until 2026-12-13 a draft
/// typed on either side was mirrored to the other, and the user had it removed as of no use.
///
/// The terminal's input is read from its screen with styles (fugue-server's VT format), which
/// tells typed text from the agents' faint placeholders and gives the cursor. Deck empties it by
/// deleting backwards (Backspace, a no-op on an empty input in these agents), and forwards too
/// when the cursor is not at the end. Cursor CLI shows its cursor only while its terminal has
/// focus, which it has not while the user types in Deck: before deleting, Deck tells it the
/// terminal has focus for a moment (the focus-in report it asked for), reads where the cursor
/// is, and tells it the focus left.
extension DeckStore {
    /// How often the selected tab's terminal is looked at (`terminalInputTick`).
    static let terminalInputInterval: UInt64 = 700_000_000

    /// The selected tab's terminal, when its agent is Claude Code, Codex (or TRAE) or Cursor CLI
    /// in a terminal on this Mac hosted by fugue-server. None while the agent shows a screen only
    /// the user answers (trust this folder, hooks, an update): a key there picks an option.
    func terminalInputTarget() -> (threadKey: String, port: DeckTerminalInputPort)? {
        guard activeTranscript?.interstitial == nil else { return nil }
        if let override = terminalInputPortOverride {
            guard let key = activeThreadKey, let port = override(key) else { return nil }
            return (key, port)
        }
        guard !isDemoShowcase, let key = activeThreadKey, let blk = selectedBlock,
              isThisMacTerminal(blk.block_id), let server = localServer else { return nil }
        guard Self.readsTerminalInput(source: activeTranscript?.source ?? "", programName: blk.program_name, agentName: blk.agentName) else { return nil }
        return (key, Self.terminalInputPort(server: server, blockID: blk.block_id,
                                            submits: serverSubmitsPrompts(hostID: DeckHostConfig.localMac.id)))
    }

    /// The terminal a model / effort switch is typed into (`DeckStore+ModelSwitch`): the selected
    /// tab's (`terminalInputTarget`), or an agy tab's on this Mac. Deck reads agy's input box (a
    /// `>` row between two rules) only for a switch, to type it while the box is empty and see it
    /// taken; it does not empty agy's box before a prompt, nor follow it otherwise.
    func terminalSettingsInputTarget() -> (threadKey: String, port: DeckTerminalInputPort)? {
        if let target = terminalInputTarget() { return target }
        guard terminalInputPortOverride == nil, activeTranscript?.interstitial == nil, !isDemoShowcase,
              currentThreadAgentPreset == .agy, let key = activeThreadKey, let blk = selectedBlock,
              isThisMacTerminal(blk.block_id), let server = localServer else { return nil }
        let shared = Self.terminalInputPort(server: server, blockID: blk.block_id,
                                            submits: serverSubmitsPrompts(hostID: DeckHostConfig.localMac.id))
        let blockID = blk.block_id
        let port = DeckTerminalInputPort(
            readBox: {
                guard let vt = try? await server.captureVT(blockID: blockID) else { return nil }
                return DeckTerminalInputBox.parse(vt: vt, antigravity: true)
            },
            write: shared.write,
            submit: shared.submit
        )
        return (key, port)
    }

    /// The agents whose input box Deck reads and writes: Claude Code, Codex and TRAE (read as
    /// Codex), Cursor CLI (which calls itself "Grok Build"). Antigravity draws its own
    /// otherwise and is left alone. Cursor CLI runs under node; Fugue names its foreground process
    /// `cursor-agent`, also when it was started as `agent`.
    nonisolated static func readsTerminalInput(source: String, programName: String, agentName: String = "") -> Bool {
        let program = programName.lowercased()
        return ["track_a_claude", "track_a_codex", "track_a_cursor"].contains(source)
            || program.contains("claude") || program.contains("codex") || program.contains("cursor-agent")
            // fugue-server's raw process names miss them ("2.1.345", "node"): its agent does not.
            || ["Claude Code", "Codex", "Cursor"].contains(agentName)
    }

    /// Reads the screen (`block.format` `vt`) and writes (`block.write`) through this Mac's
    /// fugue-server; `submits`: it has `block.submit_prompt`.
    nonisolated static func terminalInputPort(server: DeckServerClient, blockID: String, submits: Bool = false) -> DeckTerminalInputPort {
        var submit: (@Sendable (String) async throws -> Void)?
        if submits {
            submit = { text in try await server.submitPrompt(blockID: blockID, text: text) }
        }
        return DeckTerminalInputPort(
            readBox: {
                guard let vt = try? await server.captureVT(blockID: blockID) else { return nil }
                return DeckTerminalInputBox.parse(vt: vt)
            },
            write: { text in
                try await server.writeBlock(blockID: blockID, text: text)
            },
            readSidePanel: {
                guard let vt = try? await server.captureVT(blockID: blockID) else { return nil }
                return DeckClaudeSidePanel.parse(vt: vt)
            },
            readSideChat: {
                guard let vt = try? await server.captureVT(blockID: blockID) else { return nil }
                return DeckClaudeSideChatPane.parse(vt: vt)
            },
            pressKey: { key in
                try await server.sendKey(blockID: blockID, key: key)
            },
            readBoxShowingHistory: {
                guard let vt = try? await server.captureVT(blockID: blockID) else { return nil }
                return DeckTerminalInputBox.parse(vt: vt, acceptingHistory: true)
            },
            readScreen: {
                try? await server.captureBlockPlain(blockID: blockID)
            },
            submit: submit
        )
    }

    func startTerminalInputLoop() {
        terminalInputLoop?.cancel()
        terminalInputLoop = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.terminalInputInterval)
                await self?.terminalInputTick()
                // A model or effort switch waiting for the agent goes in once it is idle.
                self?.requestTerminalSettingsApply()
            }
        }
    }

    /// Deck is driving the terminal of tab `key` itself just now.
    func terminalInputPaused(threadKey key: String) -> Bool {
        guard let pause = terminalInputPause, pause.threadKey == key else { return false }
        return Date() < pause.until
    }

    /// Follows the agent's `/btw` panel or side chat in the selected tab's terminal: one opened
    /// from Deck is read as its answer comes, and one opened in the terminal shows in Deck as well.
    func terminalInputTick() async {
        await serverSideQuestionTick()
        guard let (key, port) = terminalInputTarget(), !terminalInputPaused(threadKey: key) else { return }
        // A prompt Deck queued in Codex / TRAE that an interrupted turn left there.
        if await sendPromptsLeftByInterruptIfDue(threadKey: key) { return }
        guard serverSideQuestionTarget() == nil else { return }
        if hasOpenSideQuestion(threadKey: key) {
            await readSideQuestionPanel(threadKey: key, port: port)
            return
        }
        // No input box: the panel may hold its place, or the side chat the cursor.
        guard await port.readBox() == nil, activeThreadKey == key, !terminalInputPaused(threadKey: key),
              !hasOpenSideQuestion(threadKey: key) else { return }
        await adoptTerminalSideQuestion(threadKey: key, port: port)
    }

    /// Deck drives the selected tab's terminal itself for a while (a send, a model switch):
    /// nothing else of Deck's reads it or types into it until then.
    func pauseTerminalInput(seconds: TimeInterval) {
        guard let (key, _) = terminalInputTarget() else { return }
        terminalInputPause = DeckTerminalInputPause(threadKey: key, until: Date().addingTimeInterval(seconds))
    }

    /// Before Deck sends a prompt to the tab: empties the terminal's input box, which may hold
    /// text typed there, so the prompt does not land after it. False when the input could not be
    /// emptied, or Claude Code's side chat keeps the keys (`terminalInputFailure` says which);
    /// nothing is to be sent then.
    ///
    /// Until 2026-12-23 it gave up at once when the cursor did not read as at the text's end,
    /// so a cursor moved back, a suggestion of the agent's drawn like typed text, or a character
    /// whose width Deck and the terminal count differently kept every message from going.
    func clearTerminalInputBeforeSending() async -> Bool {
        guard let (key, port) = terminalInputTarget() else { return await clearInputByServer() }
        terminalInputPause = DeckTerminalInputPause(threadKey: key, until: Date().addingTimeInterval(4))
        terminalInputFailure = "终端输入框里有未发送的内容，Fugue Agents 没能清空它；为免两段拼在一起"
        // Another agent's side chat or panel: the server knows its keys.
        let elsewhere = serverSideQuestionTarget() != nil
        if elsewhere {
            guard await leaveServerSideQuestion() else { return false }
            terminalInputFailure = "终端输入框里有未发送的内容，Fugue Agents 没能清空它；为免两段拼在一起"
            terminalInputPause = DeckTerminalInputPause(threadKey: key, until: Date().addingTimeInterval(4))
        }
        var read = await port.readBox()
        if !elsewhere, read == nil, let pane = await port.readSideChat(), pane.focused {
            guard await Self.leaveSideChat(pane, port: port) else {
                terminalInputFailure = "终端的光标在 Claude 的 /btw 侧栏里，Fugue Agents 没能切回主对话；为免发进侧栏"
                return false
            }
            terminalInputPause = DeckTerminalInputPause(threadKey: key, until: Date().addingTimeInterval(4))
            read = await port.readBox()
        }
        if !elsewhere, read == nil, await port.readSidePanel() != nil {
            // Claude Code's /btw panel takes every key (c copies, f forks, x clears its history):
            // closed first, with Space. Esc closes it too, but where the panel was just closed in
            // the terminal it would interrupt the turn; a stray space is emptied below.
            try? await port.write(" ")
            for _ in 0..<12 {
                try? await Task.sleep(nanoseconds: 80_000_000)
                read = await port.readBox()
                if read != nil { break }
            }
            noteSidePanelClosed(threadKey: key)
        }
        guard let shown = read, !shown.text.isEmpty else { return true }
        guard var box = await Self.showingCursor(shown, port: port) else { return false }
        var probed = false
        // A few rounds: Cursor CLI's bar shows the rows above as the ones below are deleted.
        for _ in 0..<3 {
            for keys in Self.clearingKeys(box) {
                try? await port.write(keys)
                if !box.cursorAtEnd { try? await Task.sleep(nanoseconds: 60_000_000) }
            }
            var next: DeckTerminalInputBox?
            for _ in 0..<6 {
                try? await Task.sleep(nanoseconds: 80_000_000)
                guard let after = await port.readBox() else { return true }
                if after.text.isEmpty { return true }
                next = after
            }
            guard let next else { return false }
            // Nothing went: perhaps not typed text at all.
            if !probed, next.text == box.text {
                probed = true
                if await Self.givesWayToTyping(port: port) { return true }
            }
            box = next
        }
        return false
    }

    /// Gives the keys back to Claude Code's conversation from its side chat: Esc where the pane
    /// says it goes back (once: a second one, should the screen lag, would interrupt the turn),
    /// else, or when it did not, ⌃X Tab, which goes to the next panel. False when the side chat
    /// still has them.
    static func leaveSideChat(_ pane: DeckClaudeSideChatPane, port: DeckTerminalInputPort) async -> Bool {
        for keys in (pane.escLeaves ? [["\u{1B}"]] : []) + [["\u{18}", "\t"]] {
            for key in keys {
                guard (try? await port.write(key)) != nil else { return false }
                try? await Task.sleep(nanoseconds: 40_000_000)
            }
            for _ in 0..<15 {
                try? await Task.sleep(nanoseconds: 80_000_000)
                if await port.readBox() != nil { return true }
                // Closed, with a dialog of the conversation's in the input box's place.
                guard let now = await port.readSideChat() else { return true }
                if !now.focused { return true }
            }
        }
        return false
    }

    /// Whether what the box shows is the agent's own suggestion or hint, drawn as typed text is:
    /// it gives way to a typed space, where typed text stays. The space is deleted again.
    static func givesWayToTyping(port: DeckTerminalInputPort) async -> Bool {
        guard (try? await port.write(" ")) != nil else { return false }
        var gone = false
        for _ in 0..<6 {
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard let after = await port.readBox() else { break }
            if after.text.isEmpty {
                gone = true
                break
            }
        }
        try? await port.write(backspaces(1))
        return gone
    }

    /// The writes that empty `box`: Backspaces with the cursor at its end; else to the line's end
    /// (⌃E), Backspaces for what is before it, and Delete for what follows on later lines.
    static func clearingKeys(_ box: DeckTerminalInputBox) -> [String] {
        let count = clearingCount(box.text)
        if box.cursorAtEnd { return [backspaces(count)] }
        return ["\u{05}", backspaces(count), String(repeating: "\u{1B}[3~", count: count)]
    }

    /// The box as it shows its cursor. Cursor CLI draws its cursor only while its terminal has
    /// focus: told so (the focus-in report it turned on, `CSI I`), it draws it at once; told the
    /// focus left (`CSI O`) as soon as it was seen, it is as it was. Nil when it does not show.
    static func showingCursor(_ box: DeckTerminalInputBox, port: DeckTerminalInputPort) async -> DeckTerminalInputBox? {
        guard !box.cursorShown, !box.text.isEmpty else { return box }
        guard (try? await port.write(Self.focusIn)) != nil else { return nil }
        var shown: DeckTerminalInputBox?
        for _ in 0..<8 {
            try? await Task.sleep(nanoseconds: 50_000_000)
            guard let read = await port.readBox() else { break }
            if read.cursorShown {
                shown = read
                break
            }
        }
        try? await port.write(Self.focusOut)
        return shown
    }

    static let focusIn = "\u{1B}[I"
    static let focusOut = "\u{1B}[O"

    /// Backspaces that empty an input showing `text` from its end: one per character and line
    /// break, a few more for what the screen may not spell out.
    static func clearingCount(_ text: String) -> Int {
        text.count + 8
    }

    static func backspaces(_ count: Int) -> String {
        count > 0 ? String(repeating: "\u{7F}", count: count) : ""
    }
}
