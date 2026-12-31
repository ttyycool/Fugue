import AppKit
import Foundation

/// Images pasted into the composer on their way to the agent (`DeckImagePaste`): pasted into a
/// local terminal agent's input through the clipboard, or given as temporary files to an agent
/// that needs a path (an App-Server turn, an agent that does not take a pasted image).
extension DeckStore {
    /// A prompt's pasted images wait here, by the prompt's text, for the path that delivers it
    /// (a new tab, an App-Server turn, …) to take them. Unclaimed ones go after ten minutes.
    func ridePromptImages(_ images: [DeckPastedImage], with text: String) {
        let now = Date()
        promptImagesByText = promptImagesByText.filter { now.timeIntervalSince($0.value.at) < 600 }
        guard !images.isEmpty else { return }
        let key = Self.promptImageKey(text)
        let earlier = promptImagesByText[key]?.images ?? []
        promptImagesByText[key] = (earlier + images, now)
    }

    /// The pasted images that go with `text`, taken (a second call returns none).
    func takePromptImages(for text: String) -> [DeckPastedImage] {
        promptImagesByText.removeValue(forKey: Self.promptImageKey(text))?.images ?? []
    }

    func hasPromptImages(for text: String) -> Bool {
        promptImagesByText[Self.promptImageKey(text)] != nil
    }

    nonisolated static func promptImageKey(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// What the conversation shows for a prompt until the agent has written it: its text. Its
    /// pasted images show as themselves (`turnImages`), not as marks in the text.
    nonisolated static func pendingPromptText(_ text: String, imageCount: Int) -> String {
        text
    }

    /// A prompt's pasted images as its bubble shows them while the agent has not written it yet:
    /// the bytes stay in memory (`DeckTurnImages`), and the agent's own copy takes over in place.
    nonisolated static func turnImages(_ images: [DeckPastedImage]) -> [DeckTurnImage] {
        images.compactMap { DeckTurnImages.shared.image(data: $0.png) }
    }

    /// The pasted images riding with `text` (`ridePromptImages`), for its bubble; not taken.
    func promptTurnImages(for text: String) -> [DeckTurnImage] {
        Self.turnImages(promptImagesByText[Self.promptImageKey(text)]?.images ?? [])
    }

    /// Pasted images whose prompt was not sent go back to the composer of `threadKey`.
    func keepUnsentImages(_ images: [DeckPastedImage], threadKey: String?) {
        guard !images.isEmpty, let threadKey else { return }
        var list = contextChipsByThread[threadKey] ?? []
        for image in images where !list.contains(where: { $0.id == image.id }) {
            DeckPastedImages.shared.restore(image)
            list.append(DeckContextChip(path: image.id, kind: .pastedImage))
        }
        contextChipsByThread[threadKey] = list
    }

    /// Types a prompt into a terminal agent the way a person does: the pasted images first, each
    /// pasted with Ctrl+V and seen in the input (`.clipboard`), then the text and Enter (once the
    /// text shows, on a server that does that: `ClaudeTerminalDriver.typeAndSubmit`).
    /// Images that cannot be pasted that way (`.tempFile`, or the input never showed them) are
    /// temporary files the text names instead, deleted a while after Enter.
    nonisolated static func typePrompt(
        _ text: String,
        images: [DeckPastedImage],
        route: DeckImagePaste.Route,
        driver: ClaudeTerminalDriver,
        pasteboard: NSPasteboard = .general
    ) async throws {
        var remaining = images
        if route == .clipboard, !images.isEmpty {
            remaining = await DeckImagePaste.paste(images, pasteboard: pasteboard, raw: driver.raw, screen: driver.screen)
        }
        let files = remaining.isEmpty ? [] : ((try? DeckPasteTempFiles.write(remaining)) ?? [])
        defer { DeckPasteTempFiles.remove(files, after: DeckPasteTempFiles.terminalGrace) }
        let body = files.isEmpty ? text : DeckPasteTempFiles.prompt(text, naming: files)
        try await driver.typeAndSubmit(body)
    }

    /// How a prompt for terminal `blockID` gets its pasted images: through the clipboard when the
    /// terminal is on this Mac and its agent takes a pasted image, as files otherwise.
    func imageRoute(blockID: String, agentName: String) -> DeckImagePaste.Route {
        let local = isThisMacTerminal(blockID)
        return DeckImagePaste.route(agentName: agentName, isLocal: local) ?? .tempFile
    }

    /// A prompt with pasted images for the selected terminal tab, after `commands` (settings
    /// typed first). Without a terminal to drive, the images go as files the text names.
    func sendTerminalPrompt(_ text: String, images: [DeckPastedImage], after commands: [String] = [], threadKey: String?) {
        let agentName = activeThreadAgentName
        guard let blk = selectedBlock, let driver = terminalDriver(blockID: blk.block_id, hostID: selectedHostID) else {
            let files = (try? DeckPasteTempFiles.write(images)) ?? []
            DeckPasteTempFiles.remove(files, after: DeckPasteTempFiles.terminalGrace)
            sendInOrder(commands + [Self.promptSequence(DeckPasteTempFiles.prompt(text, naming: files))])
            return
        }
        let route = imageRoute(blockID: blk.block_id, agentName: agentName)
        let pasteboard = imagePasteboard
        Task { @MainActor [weak self] in
            // A CLI on this Mac's server's app-server: the images go with the turn as files.
            if commands.isEmpty, let self, self.thisMacHostsAppServer,
               let files = try? DeckPasteTempFiles.write(images) {
                if await self.sendHostedAppServerPrompt(block: blk, text: text, imageFiles: files) {
                    DeckPasteTempFiles.remove(files, after: DeckPasteTempFiles.terminalGrace)
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    await self.refreshActiveBlockDetails(silent: true, background: true)
                    return
                }
                DeckPasteTempFiles.remove(files)
            }
            for (index, command) in commands.enumerated() {
                if index > 0 { try? await Task.sleep(nanoseconds: 400_000_000) }
                self?.sendRawInput(command, prompt: true)
            }
            if !commands.isEmpty { try? await Task.sleep(nanoseconds: 400_000_000) }
            do {
                try await Self.typePrompt(text, images: images, route: route, driver: driver, pasteboard: pasteboard)
            } catch {
                self?.dropPendingPrompt(sequence: Self.pendingPromptText(text, imageCount: images.count), threadKey: threadKey)
                self?.keepUnsentImages(images, threadKey: threadKey)
                self?.showToast("发送到终端失败：\(error.localizedDescription)")
            }
            try? await Task.sleep(nanoseconds: 300_000_000)
            await self?.refreshActiveBlockDetails(silent: true, background: true)
        }
    }

    /// Writes pasted images for an App-Server turn: the `localImage` paths, deleted by
    /// `releaseAppServerImages` once the server has the turn.
    func appServerImagePaths(for text: String) -> [String] {
        let images = takePromptImages(for: text)
        guard !images.isEmpty else { return [] }
        do {
            return try DeckPasteTempFiles.write(images)
        } catch {
            showToast("无法准备粘贴的图片：\(error.localizedDescription)")
            return []
        }
    }

    func releaseAppServerImages(_ paths: [String]) {
        DeckPasteTempFiles.remove(paths, after: DeckPasteTempFiles.appServerGrace)
    }
}
