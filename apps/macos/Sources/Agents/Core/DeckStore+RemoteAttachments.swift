import Foundation
import FugueRPCWire

/// Why a file was not sent to the remote host its conversation is on.
enum DeckAttachmentUploadError: LocalizedError, Equatable {
    case notConnected(String)
    case oldServer(String)
    case folder
    case tooLarge

    var errorDescription: String? {
        switch self {
        case .notConnected(let host): return "未连接到 \(host)，附件没有传过去"
        case .oldServer(let host): return "更新 \(host) 上的 Fugue Server 后，那里的对话才能添加附件"
        case .folder: return "文件夹无法传到远端主机，请添加文件"
        case .tooLarge: return "附件超过 12 MB，无法传到远端主机"
        }
    }
}

public extension DeckServerClient {
    /// Keeps a file on the server's machine; returns its path there.
    func saveAttachment(name: String, data: Data) async throws -> String {
        var upload = FugueAttachmentUpload(name: name, data: data)
        while let piece = upload.next {
            try Task.checkCancellation()
            try upload.take(await rpcRaw(method: FugueAttachmentUpload.method, params: piece, timeout: 60))
        }
        return upload.path ?? ""
    }
}

/// Attachments of a conversation on a remote host: its agent reads files there, so each goes to
/// the host's server as soon as it is added, and the prompt names its path there. A prompt sent
/// before they are there waits for them, still in the composer.
extension DeckStore {
    struct AttachmentUploadKey: Hashable {
        let hostID: String
        let chipID: String
    }

    struct AttachmentUpload {
        let task: Task<String, Error>
        /// The file on the host, once it is there.
        var path: String?
    }

    /// The remote host whose agent the composer's prompt goes to; nil for this Mac.
    var composerAttachmentHostID: String? {
        guard !effectiveComposerIsLocal else { return nil }
        if pendingAgentSwitch == nil, let tab = activePendingTab { return tab.hostID }
        return effectiveComposerHostID
    }

    /// Why files of this Mac cannot go to `hostID` now; nil when they can.
    func attachmentRefusal(hostID: String) -> DeckAttachmentUploadError? {
        guard connectedClient(hostID: hostID) != nil else { return .notConnected(hostDisplayName(hostID)) }
        guard directServerFeatures[hostID]?.contains(FugueAttachmentUpload.feature) == true else {
            return .oldServer(hostDisplayName(hostID))
        }
        return nil
    }

    /// The file or pasted image of a chip, as it goes to a host.
    nonisolated private static func attachmentBytes(_ chip: DeckContextChip) throws -> Data {
        if chip.kind == .pastedImage { return DeckPastedImages.shared.png(for: chip.id) ?? Data() }
        let url = URL(fileURLWithPath: chip.path)
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
        guard values.isDirectory != true else { throw DeckAttachmentUploadError.folder }
        guard (values.fileSize ?? 0) <= FugueAttachmentUpload.maxBytes else { throw DeckAttachmentUploadError.tooLarge }
        return try Data(contentsOf: url)
    }

    /// Sends a chip's file to `hostID`. One that fails is told, and leaves the composer.
    func uploadAttachment(_ chip: DeckContextChip, hostID: String, composerKey: String) {
        guard let client = connectedClient(hostID: hostID) else { return }
        let key = AttachmentUploadKey(hostID: hostID, chipID: chip.id)
        attachmentUploads[key]?.task.cancel()
        let task = Task.detached(priority: .userInitiated) {
            let data = try Self.attachmentBytes(chip)
            guard data.count <= FugueAttachmentUpload.maxBytes else { throw DeckAttachmentUploadError.tooLarge }
            let path = try await client.saveAttachment(name: chip.fileName, data: data)
            // The conversation shows the image at once, without asking the host for it.
            if chip.kind != .file { DeckTurnImages.shared.rememberSentFile(path, data: data) }
            return path
        }
        attachmentUploads[key] = AttachmentUpload(task: task)
        Task { [weak self] in
            let result = await task.result
            guard let self, self.attachmentUploads[key]?.task == task else { return }
            switch result {
            case .success(let path):
                self.attachmentUploads[key]?.path = path
            case .failure(let error):
                self.attachmentUploads.removeValue(forKey: key)
                guard self.contextChipsByThread[composerKey]?.contains(where: { $0.id == chip.id }) == true else { return }
                self.contextChipsByThread[composerKey]?.removeAll { $0.id == chip.id }
                if chip.kind == .pastedImage { DeckPastedImages.shared.remove([chip.id]) }
                self.showToast((error as? DeckAttachmentUploadError)?.errorDescription ?? "附件没能传到 \(self.hostDisplayName(hostID))：\(error.localizedDescription)")
            }
        }
    }

    /// `chips` as the agent on `hostID` reads them: attachments named by their path there. Nil
    /// while one is not there yet.
    func chips(_ chips: [DeckContextChip], on hostID: String) -> [DeckContextChip]? {
        var there: [DeckContextChip] = []
        for chip in chips {
            guard chip.isAttachment else { there.append(chip); continue }
            guard let path = attachmentUploads[AttachmentUploadKey(hostID: hostID, chipID: chip.id)]?.path else { return nil }
            there.append(DeckContextChip(path: path, kind: chip.kind == .file ? .file : .image))
        }
        return there
    }

    /// Sends the prompt in composer `key` once its attachments are on `hostID`. One that was added
    /// for another computer goes to this one now. Nothing is sent when one of them fails.
    func sendOnceAttached(_ chips: [DeckContextChip], hostID: String, composerKey key: String, folderChecked: Bool) {
        guard !attachmentSendsWaiting.contains(key) else { return }
        let attachments = chips.filter(\.isAttachment)
        for chip in attachments where attachmentUploads[AttachmentUploadKey(hostID: hostID, chipID: chip.id)] == nil {
            uploadAttachment(chip, hostID: hostID, composerKey: key)
        }
        attachmentSendsWaiting.insert(key)
        showToast("正在把附件传到 \(hostDisplayName(hostID))，传完自动发送")
        let uploads = attachments.map { AttachmentUploadKey(hostID: hostID, chipID: $0.id) }
            .compactMap { key in attachmentUploads[key].map { (key, $0.task) } }
        Task { [weak self] in
            var sent = true
            for (upload, task) in uploads {
                switch await task.result {
                case .success(let path): self?.attachmentUploads[upload]?.path = path
                case .failure: sent = false
                }
            }
            guard let self else { return }
            self.attachmentSendsWaiting.remove(key)
            guard sent, self.activeComposerKey == key, self.composerAttachmentHostID == hostID,
                  self.chips(self.contextChipsByThread[key] ?? [], on: hostID) != nil else { return }
            self.sendComposerMessage(folderChecked: folderChecked)
        }
    }

    /// The prompt has gone: an attachment added again is read again.
    func forgetAttachmentUploads(_ chips: [DeckContextChip], hostID: String) {
        for chip in chips { attachmentUploads.removeValue(forKey: AttachmentUploadKey(hostID: hostID, chipID: chip.id)) }
    }
}
