import AppKit
import ApplicationServices
import CoreGraphics
import FugueServerSettingsKit

/// Asks macOS for a permission for this bundle ("Fugue Server": the helper and fugue-server share
/// its identifier and signature, so a grant to one is the other's). macOS shows its prompt to, and
/// adds the list entry for, an app with a user interface like this helper; for fugue-server, a
/// background process, it does neither. Each prompt shows once per app; the pane, opened after
/// asking when requested, is where the user switches the entry on.
///
/// The entry is "Fugue Server" for Accessibility. For Screen Recording macOS goes by the
/// outermost app around the program, "Fugue" while this bundle sits in Fugue.app (seen for
/// fugue-server in tccd's log, 2026-12-12; not checked for this helper's own request): the
/// settings name the app to switch on per permission (`ServerPermissionsDTO.entry`).
@MainActor
enum HelperPermissionPrompter {
    static func ask(_ request: FugueServerHelper.PermissionRequest) {
        switch request.kind {
        case .accessibility:
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        case .screenRecording:
            if !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
        case .fullDiskAccess, .automation:
            break
        }
        guard request.openSettings || !request.kind.hasPrompt else { return }
        // After the prompt, so the list the pane shows has the new entry.
        DispatchQueue.main.asyncAfter(deadline: .now() + (request.kind.hasPrompt ? 1 : 0)) {
            NSWorkspace.shared.open(request.kind.settingsURL)
        }
    }
}
