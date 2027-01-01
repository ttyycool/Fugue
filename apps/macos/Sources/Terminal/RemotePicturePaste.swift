import AppKit
import FugueRPCWire
import UniformTypeIdentifiers

extension FugueServerClient {
    /// Keeps a file on the server's machine; returns its path there. Blocking: not on the main thread.
    func saveAttachment(name: String, data: Data) throws -> String {
        var upload = FugueAttachmentUpload(name: name, data: data)
        while let piece = upload.next {
            try upload.take(callRaw(method: FugueAttachmentUpload.method, params: piece, timeout: 60))
        }
        return upload.path ?? ""
    }
}

/// A picture alone on the clipboard, pasted into a terminal on a remote host: the agents there
/// would look for it on their own computer's clipboard. Its server keeps the picture, and its
/// path there is pasted, which the agents take as the picture.
extension TerminalInputController {
    /// Tells the user why a picture did not go; tests substitute their own.
    static var reportUnsentPicture: (NSWindow?, String) -> Void = { window, message in
        guard let window, window.isVisible, window.alphaValue > 0, NSApp.activationPolicy() == .regular,
              window.attachedSheet == nil else { NSSound.beep(); return }
        let alert = NSAlert()
        alert.messageText = L("Could not paste the picture")
        alert.informativeText = message
        alert.beginSheetModal(for: window)
    }

    private static let pictureTypes: [NSPasteboard.PasteboardType] =
        [.png, .tiff, NSPasteboard.PasteboardType(UTType.jpeg.identifier), NSPasteboard.PasteboardType(UTType.heic.identifier)]

    /// Whether a paste now would send a picture to the terminal's remote host.
    var canPasteRemotePicture: Bool {
        guard let pane = host?.pane, pane.acceptsInput, pane.serverClient?.remoteHostID != nil,
              pasteboard.string(forType: .string)?.isEmpty ?? true else { return false }
        return pasteboard.availableType(from: Self.pictureTypes) != nil
    }

    /// The clipboard's picture as PNG, which every agent reads.
    private var clipboardPNG: Data? {
        guard let type = pasteboard.availableType(from: Self.pictureTypes), let data = pasteboard.data(forType: type) else { return nil }
        return type == .png ? data : NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:])
    }

    /// False when this is no such paste.
    @discardableResult
    func pasteRemotePicture() -> Bool {
        guard canPasteRemotePicture, let host, let server = host.pane.serverClient, let png = clipboardPNG else { return false }
        host.pane.markDesktopInteraction()
        let name = server.remoteHostName ?? L("the remote host")
        guard server.features?.contains(FugueAttachmentUpload.feature) == true else {
            Self.reportUnsentPicture(host.inputWindow, L(format: "Update Fugue Server on %@ to paste pictures there.", name))
            return true
        }
        guard png.count <= FugueAttachmentUpload.maxBytes else {
            Self.reportUnsentPicture(host.inputWindow, L("Pictures for a remote host can be 12 MB at most."))
            return true
        }
        let pane = host.pane
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let sent = Result { try server.saveAttachment(name: "pasted.png", data: png) }
            DispatchQueue.main.async {
                guard let self, let host = self.host, host.pane === pane else { return }
                switch sent {
                case .success(let path): self.sendPastedText(path)
                case .failure: Self.reportUnsentPicture(host.inputWindow, L(format: "The picture could not be sent to %@. Try again.", name))
                }
            }
        }
        return true
    }
}
